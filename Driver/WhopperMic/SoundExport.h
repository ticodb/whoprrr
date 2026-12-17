// The driver owns the only writable mapping. A client may open a pending name
// once. Acknowledging it removes the name while both mappings remain live.
#include "../../Sources/CMixerDSP/include/SoundRingLayout.h"
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <sched.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#ifndef WHOPRRR_SOUND_EXPORT_TEST
#include <Security/Security.h>
#include <SystemConfiguration/SystemConfiguration.h>
#include <sys/sysctl.h>
#endif

enum { kSoundMixExport = 'wsmx' };

static pthread_mutex_t gExportControl = PTHREAD_MUTEX_INITIALIZER;
static _Atomic(WhoprrrSoundRingRegion*) gExportRegion;
static _Atomic unsigned gExportUsers;
static _Atomic uint64_t gExportRate = 48000;
static char gExportName[WhoprrrSoundRingNameLength + 1];
static CFStringRef gExportNonce;
static pid_t gExportOwner;
static bool gExportDelivered;
static uintptr_t gExportTicket;
static uint64_t gExportDeadline;
static Float32 gExportCallScratch[kRingFrames * kChannels];

static bool ExportCallerAllowed(pid_t pid) {
    if (pid <= 0) return false;
#ifdef WHOPRRR_SOUND_EXPORT_TEST
    return pid == getpid(); // Built as WhopperSoundExportTest.driver, never bundled.
#else
    uid_t consoleUID = (uid_t)-1;
    CFStringRef console = SCDynamicStoreCopyConsoleUser(NULL, &consoleUID, NULL);
    if (!console) return false;
    CFRelease(console);
    struct kinfo_proc process;
    size_t size = sizeof(process);
    int mib[] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, pid };
    if (consoleUID == 0 || consoleUID == (uid_t)-1 ||
        sysctl(mib, 4, &process, &size, NULL, 0) || size != sizeof(process) ||
        process.kp_proc.p_pid != pid || process.kp_eproc.e_ucred.cr_uid != consoleUID) return false;

    CFNumberRef caller = CFNumberCreate(NULL, kCFNumberIntType, &pid);
    if (!caller) return false;
    const void* keys[] = { kSecGuestAttributePid };
    const void* values[] = { caller };
    CFDictionaryRef attributes = CFDictionaryCreate(NULL, keys, values, 1,
                                                     &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFRelease(caller);
    if (!attributes) return false;
    SecCodeRef code = NULL;
    OSStatus status = SecCodeCopyGuestWithAttributes(NULL, attributes, kSecCSDefaultFlags, &code);
    CFRelease(attributes);
    if (status != errSecSuccess) return false;

    // With no Team ID (local/ad hoc), another process of the console user can
    // sign itself with one of these identifiers. PID checks also lack audit-token binding.
    CFStringRef expression = CFSTR(
#ifdef WHOPRRR_QA
        "(identifier \"gg.tico.whopper\" or identifier \"gg.tico.whopper.qa.beta\" or "
        "identifier \"gg.tico.whopper.qa.sound\" or identifier \"gg.tico.whopper.qa.call\" or "
        "identifier \"gg.tico.whopper.qa.notify2\" or identifier \"gg.tico.whopper.qa.rebuild\" or "
        "identifier \"gg.tico.whopper.sound-guard\" or identifier \"gg.tico.whopper.qa.beta.sound-guard\" or "
        "identifier \"gg.tico.whopper.qa.sound.sound-guard\" or identifier \"gg.tico.whopper.qa.call.sound-guard\" or "
        "identifier \"gg.tico.whopper.qa.notify2.sound-guard\" or identifier \"gg.tico.whopper.qa.rebuild.sound-guard\")"
#else
        "(identifier \"gg.tico.whopper\" or identifier \"gg.tico.whopper.sound-guard\")"
#endif
#ifdef WHOPRRR_TEAM_ID
        " and anchor apple generic and certificate leaf[subject.OU] = \"" WHOPRRR_TEAM_ID "\""
#endif
    );
    SecRequirementRef requirement = NULL;
    status = SecRequirementCreateWithString(expression, kSecCSDefaultFlags, &requirement);
    if (status == errSecSuccess) {
        status = SecCodeCheckValidity(code, kSecCSDefaultFlags, requirement);
        CFRelease(requirement);
    }
    CFRelease(code);
    return status == errSecSuccess;
#endif
}

static WhoprrrSoundRingRegion* PinSoundExport(void) {
    // With seq_cst ordering, a user which observes the old pointer must have
    // incremented the count before the swap. New users only see the new pointer.
    atomic_fetch_add(&gExportUsers, 1);
    return atomic_load(&gExportRegion);
}

static void UnpinSoundExport(void) {
    atomic_fetch_sub(&gExportUsers, 1);
}

static bool UnlinkSoundExport(void) {
    if (!gExportName[0]) return true;
    if (shm_unlink(gExportName) && errno != ENOENT) {
        os_log_error(OS_LOG_DEFAULT, "sound route export unlink failed errno=%{public}d", errno);
        return false;
    }
    gExportName[0] = 0;
    return true;
}

// Control queue only, under gExportControl.
static void ReplaceSoundExport(WhoprrrSoundRingRegion* next, const char* reason) {
    WhoprrrSoundRingRegion* old = atomic_load(&gExportRegion);
    if (old) atomic_store(&old->header.revoked, 1);
    atomic_store(&gExportRegion, next);
    if (!old) return;
    while (atomic_load(&gExportUsers)) sched_yield();
    munmap(old, sizeof(*old));
    os_log(OS_LOG_DEFAULT, "sound route export revoked pid=%{public}d reason=%{public}s", gExportOwner, reason);
}

static void RevokeSoundExport(const char* reason) {
    UnlinkSoundExport();
    ReplaceSoundExport(NULL, reason);
    if (gExportNonce) CFRelease(gExportNonce);
    gExportNonce = NULL;
    gExportOwner = 0;
    gExportDelivered = false;
    gExportDeadline = 0;
}

static void ExpireSoundExport(void* context) {
    pthread_mutex_lock(&gExportControl);
    if (gExportTicket == (uintptr_t)context && gExportDeadline) RevokeSoundExport("ack timeout");
    pthread_mutex_unlock(&gExportControl);
}

static WhoprrrSoundRingRegion* CreateSoundExport(char* name) {
    const char alphabet[] = "abcdefghijklmnopqrstuvwxyz234567";
    unsigned char random[WhoprrrSoundRingNameLength - 1];
    arc4random_buf(random, sizeof(random));
    name[0] = '/';
    for (size_t i = 0; i < sizeof(random); i++) name[i + 1] = alphabet[random[i] & 31];
    name[WhoprrrSoundRingNameLength] = 0;

    int fd = shm_open(name, O_CREAT | O_EXCL | O_RDWR, 0644);
    if (fd == -1) return NULL;
    struct stat info;
    WhoprrrSoundRingRegion* region = MAP_FAILED;
    int error = 0;
    if (fstat(fd, &info)) error = errno;
    else if ((info.st_mode & 0777) != 0644) error = EACCES;
    else if (ftruncate(fd, sizeof(*region))) error = errno;
    else {
        region = mmap(NULL, sizeof(*region), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        if (region == MAP_FAILED) error = errno;
    }
    close(fd);
    if (region == MAP_FAILED) {
        shm_unlink(name);
        errno = error;
        return NULL;
    }
    // Fault in both lanes off the audio thread before handing them to WriteMix.
    memset(region, 0, sizeof(*region));
    region->header.magic = WhoprrrSoundRingMagic;
    region->header.version = WhoprrrSoundRingVersion;
    region->header.headerBytes = WhoprrrSoundRingHeaderBytes;
    region->header.regionBytes = sizeof(*region);
    region->header.ringFrames = WhoprrrSoundRingFrames;
    region->header.channels = WhoprrrSoundRingChannels;
    atomic_store(&region->header.epoch, 2);
    return region;
}

static OSStatus SetSoundExport(pid_t pid, CFPropertyListRef value) {
    if (!value || CFGetTypeID(value) != CFDictionaryGetTypeID()) return kAudioHardwareIllegalOperationError;
    CFStringRef op = CFDictionaryGetValue(value, CFSTR("op"));
    CFStringRef nonce = CFDictionaryGetValue(value, CFSTR("nonce"));
    if (!op || CFGetTypeID(op) != CFStringGetTypeID() || !nonce ||
        CFGetTypeID(nonce) != CFStringGetTypeID() || CFStringGetLength(nonce) != 36) {
        return kAudioHardwareIllegalOperationError;
    }
    if (!ExportCallerAllowed(pid)) {
        os_log_error(OS_LOG_DEFAULT, "sound route export caller refused pid=%{public}d", pid);
        return kAudioHardwareIllegalOperationError;
    }

    pthread_mutex_lock(&gExportControl);
    if (gExportDeadline && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >= gExportDeadline) {
        RevokeSoundExport("ack timeout");
    }
    OSStatus status = kAudioHardwareIllegalOperationError;
    if (CFEqual(op, CFSTR("attach"))) {
        // Leave the current reader playing if a new region cannot be created.
        char name[sizeof(gExportName)];
        WhoprrrSoundRingRegion* next = CreateSoundExport(name);
        if (!next) {
            os_log_error(OS_LOG_DEFAULT, "sound route export create failed errno=%{public}d", errno);
        } else if (!UnlinkSoundExport()) {
            shm_unlink(name);
            munmap(next, sizeof(*next));
        } else {
            pthread_mutex_lock(&gSoundIOMutex);
            atomic_store(&next->header.sampleRate, atomic_load(&gExportRate));
            atomic_store(&next->header.ioRunning, atomic_load(&gIOClients) != 0);
            ReplaceSoundExport(next, "new attach");
            pthread_mutex_unlock(&gSoundIOMutex);
            if (gExportNonce) CFRelease(gExportNonce);
            gExportNonce = CFRetain(nonce);
            gExportOwner = pid;
            gExportDelivered = false;
            memcpy(gExportName, name, sizeof(name));
            gExportDeadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 2 * NSEC_PER_SEC;
            dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                             dispatch_get_global_queue(QOS_CLASS_UTILITY, 0),
                             (void*)++gExportTicket, ExpireSoundExport);
            status = noErr;
            os_log(OS_LOG_DEFAULT, "sound route export attach pid=%{public}d", pid);
        }
    } else if (gExportOwner == pid && gExportNonce && CFEqual(nonce, gExportNonce)) {
        if (CFEqual(op, CFSTR("ack")) && gExportDelivered && gExportDeadline && UnlinkSoundExport()) {
            gExportDeadline = 0;
            status = noErr;
            os_log(OS_LOG_DEFAULT, "sound route export acknowledged pid=%{public}d", pid);
        } else if (CFEqual(op, CFSTR("detach"))) {
            RevokeSoundExport("detach");
            status = noErr;
        }
    }
    pthread_mutex_unlock(&gExportControl);
    return status;
}

static CFPropertyListRef CopySoundExport(pid_t pid) {
    if (!ExportCallerAllowed(pid)) return NULL;
    pthread_mutex_lock(&gExportControl);
    CFDictionaryRef reply = NULL;
    if (gExportDeadline && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >= gExportDeadline) {
        RevokeSoundExport("ack timeout");
    }
    if (gExportOwner == pid && !gExportDelivered && gExportName[0] && gExportDeadline) {
        CFStringRef name = CFStringCreateWithCString(NULL, gExportName, kCFStringEncodingASCII);
        if (name) {
            const void* keys[] = { CFSTR("nonce"), CFSTR("name") };
            const void* values[] = { gExportNonce, name };
            reply = CFDictionaryCreate(NULL, keys, values, 2, &kCFTypeDictionaryKeyCallBacks,
                                       &kCFTypeDictionaryValueCallBacks);
            CFRelease(name);
            gExportDelivered = reply != NULL;
        }
    }
    pthread_mutex_unlock(&gExportControl);
    return reply;
}

static void ResetSoundExportBounds(WhoprrrSoundRingHeader* h, int64_t time, uint64_t rate) {
    atomic_fetch_add(&h->epoch, 1);
    atomic_store(&h->validStart, time);
    atomic_store(&h->writeEnd, time);
    atomic_store(&h->sampleRate, rate);
    atomic_store(&h->writerHeartbeat, 0);
    atomic_store(&h->cycleFrames, 0);
    atomic_store(&h->callActive, 0);
    atomic_fetch_add(&h->resets, 1);
    atomic_fetch_add(&h->epoch, 1);
}

// HAL stops the device before configuration changes. First StartIO resets before
// the device can enter WriteMix, just like the existing loopback resets.
static void ResetSoundExport(uint64_t rate, bool running) {
    atomic_store(&gExportRate, rate);
    WhoprrrSoundRingRegion* region = PinSoundExport();
    if (region) {
        ResetSoundExportBounds(&region->header, 0, rate);
        atomic_store(&region->header.ioRunning, running);
    }
    UnpinSoundExport();
}

static void StopSoundExport(void) {
    WhoprrrSoundRingRegion* region = PinSoundExport();
    if (region) atomic_store(&region->header.ioRunning, 0);
    UnpinSoundExport();
}

static void WriteSoundExport(const Float32* mix, UInt32 frames, const AudioServerPlugInIOCycleInfo* cycle) {
    // The first load is only an idle fast path. Dereference the pinned pointer.
    if (!atomic_load_explicit(&gExportRegion, memory_order_relaxed)) return;
    WhoprrrSoundRingRegion* region = PinSoundExport();
    if (!region) { UnpinSoundExport(); return; }
    WhoprrrSoundRingHeader* h = &region->header;
    SInt64 time = (SInt64)cycle->mOutputTime.mSampleTime;
    if (time < 0 || !frames || time > INT64_MAX - frames) { UnpinSoundExport(); return; }
    if (frames > kRingFrames) {
        mix += (size_t)(frames - kRingFrames) * kChannels;
        time += frames - kRingFrames;
        frames = kRingFrames;
    }
    int64_t end = time + frames;
    int64_t previous = atomic_load_explicit(&h->writeEnd, memory_order_relaxed);
    int64_t valid = atomic_load_explicit(&h->validStart, memory_order_relaxed);
    uint64_t rate = atomic_load_explicit(&gExportRate, memory_order_relaxed);
    bool first = !atomic_load_explicit(&h->cycleFrames, memory_order_relaxed);
    if (!first && time != previous) {
        atomic_fetch_add_explicit(&h->gapFrames, time > previous ? time - previous : previous - time, memory_order_relaxed);
    }
    if (!first && (time < previous || time - previous > 1024 || rate != atomic_load(&h->sampleRate))) {
        ResetSoundExportBounds(h, time, rate);
        first = true;
    }
    if (first) {
        previous = valid = time;
        atomic_store(&h->sampleRate, rate);
    }
    if (valid < end - kRingFrames) valid = end - kRingFrames;
    // Invalidate slots before reusing them. Acquiring a sample from a newer
    // cycle makes its earlier validStart store visible to the reader's recheck.
    atomic_store_explicit(&h->validStart, valid, memory_order_release);
    for (int64_t gap = previous > valid ? previous : valid; gap < time; gap++) {
        size_t slot = (size_t)gap & (kRingFrames - 1);
        atomic_store_explicit(&region->main[slot], 0, memory_order_release);
        atomic_store_explicit(&region->call[slot], 0, memory_order_release);
    }
    bool callActive = ReadSoundCalls(gExportCallScratch, frames, (UInt64)time);
    for (UInt32 i = 0; i < frames; i++) {
        size_t slot = (size_t)(time + i) & (kRingFrames - 1);
        uint64_t mainStereo, callStereo;
        memcpy(&mainStereo, mix + i * kChannels, sizeof(mainStereo));
        memcpy(&callStereo, gExportCallScratch + i * kChannels, sizeof(callStereo));
        atomic_store_explicit(&region->main[slot], mainStereo, memory_order_release);
        atomic_store_explicit(&region->call[slot], callStereo, memory_order_release);
    }
    atomic_fetch_add(&h->anchorSequence, 1);
    atomic_store(&h->anchorSampleTime, time);
    atomic_store(&h->anchorHostTime, cycle->mOutputTime.mHostTime);
    atomic_store(&h->cycleFrames, frames);
    atomic_fetch_add(&h->anchorSequence, 1);
    atomic_store_explicit(&h->callActive, callActive, memory_order_relaxed);
    uint64_t heartbeat = cycle->mCurrentTime.mHostTime;
    if (!heartbeat) heartbeat = cycle->mOutputTime.mHostTime;
    atomic_store_explicit(&h->writerHeartbeat, heartbeat, memory_order_relaxed);
    atomic_store_explicit(&h->ioRunning, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&h->cycles, 1, memory_order_relaxed);
    atomic_store_explicit(&h->writeEnd, end, memory_order_release);
    UnpinSoundExport();
}

static void AppendSoundExportDiagnostics(CFMutableArrayRef result) {
    int64_t counters[] = { -2, 0, 0, 0, 0, 0 };
    WhoprrrSoundRingRegion* region = PinSoundExport();
    if (region) {
        WhoprrrSoundRingHeader* h = &region->header;
        counters[1] = atomic_load(&h->cycles);
        counters[2] = atomic_load(&h->gapFrames);
        counters[3] = atomic_load(&h->resets);
        counters[4] = atomic_load(&h->epoch);
        counters[5] = atomic_load(&h->ioRunning);
    }
    UnpinSoundExport();
    CFMutableArrayRef row = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
    if (!row) return;
    for (size_t i = 0; i < sizeof(counters) / sizeof(*counters); i++) {
        CFNumberRef number = CFNumberCreate(NULL, kCFNumberSInt64Type, &counters[i]);
        if (!number) break;
        CFArrayAppendValue(row, number);
        CFRelease(number);
    }
    if (CFArrayGetCount(row) == sizeof(counters) / sizeof(*counters)) CFArrayAppendValue(result, row);
    CFRelease(row);
}
