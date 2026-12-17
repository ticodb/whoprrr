// A temporary HAL plug-in that publishes no devices and never enters audio IO.
#include <CoreAudio/AudioServerPlugIn.h>
#include <errno.h>
#include <fcntl.h>
#include <os/log.h>
#include <pthread.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#include "include/ProbeShared.h"

static AudioServerPlugInDriverInterface interface;
static AudioServerPlugInDriverInterface *interfacePtr = &interface;
static AudioServerPlugInDriverRef const driver = &interfacePtr;
static _Atomic ULONG references;
static atomic_bool initialized;
static os_log_t logHandle;

static int LogResult(const char *step, int error) {
    os_log(logHandle, "%{public}s: errno=%{public}d", step, error);
    return error;
}

static void *RunProbe(__unused void *context) {
    int fd = shm_open(WHOPRRR_PROBE_NAME, O_CREAT | O_EXCL | O_RDWR, 0644);
    int openError = LogResult("shm_open", fd == -1 ? errno : 0);
    if (openError) return NULL; // Never unlink a name this instance didn't create.

    int truncateError = LogResult("ftruncate", ftruncate(fd, sizeof(WhoprrrProbeHeader)) == -1 ? errno : 0);
    WhoprrrProbeHeader *header = MAP_FAILED;
    if (!truncateError) {
        header = mmap(NULL, sizeof(*header), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    }
    int mapError = truncateError ? -1 : LogResult("mmap", header == MAP_FAILED ? errno : 0);
    int closeError = LogResult("close", close(fd) == -1 ? errno : 0);
    if (header == MAP_FAILED) {
        LogResult("shm_unlink (setup failed)", shm_unlink(WHOPRRR_PROBE_NAME) == -1 ? errno : 0);
        return NULL;
    }

    header->openError = openError;
    header->truncateError = truncateError;
    header->mapError = mapError;
    header->closeError = closeError;
    atomic_store_explicit(&header->unlinkError, -1, memory_order_relaxed);
    atomic_store_explicit(&header->magic, WHOPRRR_PROBE_MAGIC, memory_order_release);

    const uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    const struct timespec interval = { .tv_nsec = 100 * NSEC_PER_MSEC };
    bool attemptedUnlink = false;
    // Keep the existing mapping live for another 20 seconds after removing the name.
    for (unsigned tick = 0; tick < 500; ++tick) {
        nanosleep(&interval, NULL);
        uint64_t elapsed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start;
        if (!attemptedUnlink && elapsed >= 30 * NSEC_PER_SEC) {
            int error = LogResult("shm_unlink", shm_unlink(WHOPRRR_PROBE_NAME) == -1 ? errno : 0);
            atomic_store_explicit(&header->unlinkError, error, memory_order_release);
            attemptedUnlink = true;
        }
        if (elapsed >= 50 * NSEC_PER_SEC) break;
        atomic_fetch_add_explicit(&header->counter, 1, memory_order_relaxed);
    }
    if (!attemptedUnlink) {
        int error = LogResult("shm_unlink (worker ending early)", shm_unlink(WHOPRRR_PROBE_NAME) == -1 ? errno : 0);
        atomic_store_explicit(&header->unlinkError, error, memory_order_release);
    }
    LogResult("munmap", munmap(header, sizeof(*header)) == -1 ? errno : 0);
    return NULL;
}

static OSStatus Initialize(AudioServerPlugInDriverRef d, __unused AudioServerPlugInHostRef host) {
    if (d != driver) return kAudioHardwareBadObjectError;
    if (atomic_exchange(&initialized, true)) return noErr;

    logHandle = os_log_create("gg.tico.whopper.probe", "shm");
    os_log(logHandle, "Starting shared-memory probe, uid=%{public}u", geteuid());
    pthread_attr_t attributes;
    int error = LogResult("pthread_attr_init", pthread_attr_init(&attributes));
    if (error) return noErr;
    error = LogResult("pthread_attr_setdetachstate", pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED));
    if (!error) {
        pthread_t thread;
        LogResult("pthread_create", pthread_create(&thread, &attributes, RunProbe, NULL));
    }
    LogResult("pthread_attr_destroy", pthread_attr_destroy(&attributes));
    return noErr;
}

static ULONG AddRef(void *d) {
    return d == driver ? atomic_fetch_add(&references, 1) + 1 : 0;
}

static ULONG Release(void *d) {
    if (d != driver) return 0;
    ULONG count = atomic_load(&references);
    while (count && !atomic_compare_exchange_weak(&references, &count, count - 1)) {}
    return count ? count - 1 : 0;
}

static HRESULT QueryInterface(void *d, REFIID uuid, LPVOID *out) {
    if (!out) return E_POINTER;
    *out = NULL;
    if (d != driver) return E_NOINTERFACE;
    CFUUIDBytes unknown = CFUUIDGetUUIDBytes(IUnknownUUID);
    CFUUIDBytes audio = CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID);
    if (memcmp(&uuid, &unknown, sizeof(uuid)) && memcmp(&uuid, &audio, sizeof(uuid))) return E_NOINTERFACE;
    AddRef(d);
    *out = driver;
    return S_OK;
}

static OSStatus PropertySize(AudioServerPlugInDriverRef d, AudioObjectID object,
                             const AudioObjectPropertyAddress *address, UInt32 *size) {
    if (d != driver || object != kAudioObjectPlugInObject) return kAudioHardwareBadObjectError;
    if (!address || !size) return kAudioHardwareIllegalOperationError;
    if (address->mScope != kAudioObjectPropertyScopeGlobal || address->mElement != kAudioObjectPropertyElementMain)
        return kAudioHardwareUnknownPropertyError;
    switch (address->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass: *size = sizeof(AudioClassID); break;
        case kAudioObjectPropertyOwner:
        case kAudioPlugInPropertyTranslateUIDToDevice:
        case kAudioPlugInPropertyTranslateUIDToBox:
        case kAudioPlugInPropertyTranslateUIDToClockDevice: *size = sizeof(AudioObjectID); break;
        case kAudioObjectPropertyManufacturer:
        case kAudioPlugInPropertyResourceBundle: *size = sizeof(CFStringRef); break;
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList:
        case kAudioPlugInPropertyBoxList:
        case kAudioPlugInPropertyClockDeviceList: *size = 0; break;
        default: return kAudioHardwareUnknownPropertyError;
    }
    return noErr;
}

static Boolean HasProperty(AudioServerPlugInDriverRef d, AudioObjectID object, __unused pid_t pid,
                           const AudioObjectPropertyAddress *address) {
    UInt32 size;
    return PropertySize(d, object, address, &size) == noErr;
}

static OSStatus IsPropertySettable(AudioServerPlugInDriverRef d, AudioObjectID object, __unused pid_t pid,
                                   const AudioObjectPropertyAddress *address, Boolean *settable) {
    UInt32 size;
    if (!settable) return kAudioHardwareIllegalOperationError;
    *settable = false;
    return PropertySize(d, object, address, &size);
}

static OSStatus GetPropertyDataSize(AudioServerPlugInDriverRef d, AudioObjectID object, __unused pid_t pid,
                                   const AudioObjectPropertyAddress *address, __unused UInt32 qualifierSize,
                                   __unused const void *qualifier, UInt32 *size) {
    return PropertySize(d, object, address, size);
}

static OSStatus GetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID object, __unused pid_t pid,
                               const AudioObjectPropertyAddress *address, __unused UInt32 qualifierSize,
                               __unused const void *qualifier, UInt32 capacity, UInt32 *size, void *data) {
    OSStatus status = PropertySize(d, object, address, size);
    if (status != noErr || *size == 0) return status;
    if (capacity < *size || !data) return kAudioHardwareBadPropertySizeError;
    switch (address->mSelector) {
        case kAudioObjectPropertyBaseClass: *(AudioClassID *)data = kAudioObjectClassID; break;
        case kAudioObjectPropertyClass: *(AudioClassID *)data = kAudioPlugInClassID; break;
        case kAudioObjectPropertyManufacturer: *(CFStringRef *)data = CFRetain(CFSTR("Whoprrr")); break;
        case kAudioPlugInPropertyResourceBundle: *(CFStringRef *)data = CFRetain(CFSTR("")); break;
        default: *(AudioObjectID *)data = kAudioObjectUnknown; break;
    }
    return noErr;
}

// HAL can call every interface slot. Reject requests that would need a device.
static OSStatus CreateDevice(__unused AudioServerPlugInDriverRef d, __unused CFDictionaryRef desc,
                             __unused const AudioServerPlugInClientInfo *client, __unused AudioObjectID *object) {
    return kAudioHardwareUnsupportedOperationError;
}
static OSStatus NoDevice(__unused AudioServerPlugInDriverRef d, __unused AudioObjectID object) {
    return kAudioHardwareBadObjectError;
}
static OSStatus NoClient(AudioServerPlugInDriverRef d, AudioObjectID object, __unused const AudioServerPlugInClientInfo *client) {
    return NoDevice(d, object);
}
static OSStatus NoConfig(AudioServerPlugInDriverRef d, AudioObjectID object, __unused UInt64 action, __unused void *info) {
    return NoDevice(d, object);
}
static OSStatus NoIO(AudioServerPlugInDriverRef d, AudioObjectID object, __unused UInt32 client) {
    return NoDevice(d, object);
}
static OSStatus NoTimestamp(AudioServerPlugInDriverRef d, AudioObjectID object, __unused UInt32 client,
                            __unused Float64 *sample, __unused UInt64 *host, __unused UInt64 *seed) {
    return NoDevice(d, object);
}
static OSStatus NoOperation(AudioServerPlugInDriverRef d, AudioObjectID object, __unused UInt32 client,
                            __unused UInt32 operation, Boolean *willDo, Boolean *inPlace) {
    if (willDo) *willDo = false;
    if (inPlace) *inPlace = false;
    return NoDevice(d, object);
}
static OSStatus NoCycle(AudioServerPlugInDriverRef d, AudioObjectID object, __unused UInt32 client,
                        __unused UInt32 operation, __unused UInt32 frames, __unused const AudioServerPlugInIOCycleInfo *info) {
    return NoDevice(d, object);
}
static OSStatus NoBuffers(AudioServerPlugInDriverRef d, AudioObjectID object, __unused AudioObjectID stream,
                          __unused UInt32 client, __unused UInt32 operation, __unused UInt32 frames,
                          __unused const AudioServerPlugInIOCycleInfo *info, __unused void *main, __unused void *secondary) {
    return NoDevice(d, object);
}
static OSStatus SetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID object, __unused pid_t pid,
                               const AudioObjectPropertyAddress *address, __unused UInt32 qualifierSize,
                               __unused const void *qualifier, __unused UInt32 size, __unused const void *data) {
    UInt32 propertySize;
    OSStatus status = PropertySize(d, object, address, &propertySize);
    return status == noErr ? kAudioHardwareIllegalOperationError : status;
}

static AudioServerPlugInDriverInterface interface = {
    .QueryInterface = QueryInterface, .AddRef = AddRef, .Release = Release,
    .Initialize = Initialize, .CreateDevice = CreateDevice, .DestroyDevice = NoDevice,
    .AddDeviceClient = NoClient, .RemoveDeviceClient = NoClient,
    .PerformDeviceConfigurationChange = NoConfig, .AbortDeviceConfigurationChange = NoConfig,
    .HasProperty = HasProperty, .IsPropertySettable = IsPropertySettable,
    .GetPropertyDataSize = GetPropertyDataSize, .GetPropertyData = GetPropertyData, .SetPropertyData = SetPropertyData,
    .StartIO = NoIO, .StopIO = NoIO, .GetZeroTimeStamp = NoTimestamp, .WillDoIOOperation = NoOperation,
    .BeginIOOperation = NoCycle, .DoIOOperation = NoBuffers, .EndIOOperation = NoCycle,
};

void *WhoprrrProbe_Create(__unused CFAllocatorRef allocator, CFUUIDRef requestedType) {
    return requestedType && CFEqual(requestedType, kAudioServerPlugInTypeUUID) ? driver : NULL;
}
