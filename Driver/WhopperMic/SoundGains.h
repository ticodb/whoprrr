// Included by the Sound variant only. The callback reads targets and keeps its ramp progress without the HAL lock.
enum { kSoundGainTable = 'wsgn', kSoundMaxGains = 512, kSoundMaxOverflowClients = 512 };
static CFDictionaryRef gGainTable;
static _Atomic UInt32 gPendingGainBits;
static _Atomic UInt32 gGainRampFrames = 480;
static os_log_t gSoundLog;
static struct {
    UInt32 id;
    pid_t pid;
    CFStringRef bundleID;
    CFStringRef attributedClient;
    Boolean resolved;
    UInt64 registeredAt;
    UInt64 resolvedAt;
    _Atomic UInt64 firstOutputAt;
    _Atomic UInt64 target;
    _Atomic UInt64 applied;
    _Atomic UInt64 callRoute;
} gClients[kSoundClientCount];

typedef struct SoundOverflowClient {
    UInt32 id;
    pid_t pid;
    CFStringRef bundle;
    CFStringRef key;
    struct SoundOverflowClient* next;
} SoundOverflowClient;

static SoundOverflowClient* gOverflowHead;
static SoundOverflowClient* gOverflowTail;
static size_t gOverflowCount;

static void PublishSoundCall(size_t slot) {
    UInt32 id = gClients[slot].id;
    UInt32 route = AssignSoundCall(id, gClients[slot].pid);
    atomic_store_explicit(&gClients[slot].callRoute, ((UInt64)id << 32) | route, memory_order_release);
}

static OSStatus SetSoundCalls(CFPropertyListRef value) {
    if (!value || CFGetTypeID(value) != CFArrayGetTypeID() || CFArrayGetCount(value) > kSoundClientCount) {
        return kAudioHardwareIllegalOperationError;
    }
    pid_t pids[kSoundClientCount];
    size_t count = (size_t)CFArrayGetCount(value);
    for (size_t i = 0; i < count; i++) {
        CFNumberRef number = CFArrayGetValueAtIndex(value, (CFIndex)i);
        SInt64 pid;
        if (CFGetTypeID(number) != CFNumberGetTypeID() ||
            !CFNumberGetValue(number, kCFNumberSInt64Type, &pid) || pid < 2 || pid > INT32_MAX) {
            return kAudioHardwareIllegalOperationError;
        }
        pids[i] = (pid_t)pid;
    }
    pthread_mutex_lock(&gMutex);
    memcpy(gSoundCallPIDs, pids, count * sizeof(pid_t));
    gSoundCallPIDCount = count;
    // Free departed callers before allocating slots for newly detected clients.
    for (size_t i = 0; i < kSoundClientCount; i++) {
        if (gClients[i].id && !IsSoundCallPID(gClients[i].pid)) PublishSoundCall(i);
    }
    for (size_t i = 0; i < kSoundClientCount; i++) {
        if (gClients[i].id && IsSoundCallPID(gClients[i].pid)) PublishSoundCall(i);
    }
    pthread_mutex_unlock(&gMutex);
    return noErr;
}

static UInt32 SoundGainBits(Float32 gain) {
    UInt32 bits;
    memcpy(&bits, &gain, sizeof(bits));
    return bits;
}

static Float32 SoundGainFromBits(UInt32 bits) {
    Float32 gain;
    memcpy(&gain, &bits, sizeof(gain));
    return gain;
}

static UInt64 SoundClientGain(UInt32 id, Float32 gain) {
    return ((UInt64)id << 32) | SoundGainBits(gain);
}

static Float32 PendingSoundGain(void) {
    return SoundGainFromBits(atomic_load_explicit(&gPendingGainBits, memory_order_relaxed));
}

typedef struct {
    CFStringRef bundle;
    CFNumberRef gain;
    CFIndex length;
} SoundPrefixMatch;

static void MatchSoundPrefix(const void* key, const void* value, void* context) {
    SoundPrefixMatch* match = context;
    const CFIndex markerLength = 8; // "@prefix:"
    CFIndex length = CFStringGetLength(key) - markerLength;
    if (length <= match->length || length >= CFStringGetLength(match->bundle) ||
        !CFStringHasPrefix(key, CFSTR("@prefix:")) ||
        CFStringGetCharacterAtIndex(key, markerLength + length - 1) != '.') return;
    for (CFIndex i = 0; i < length; i++) {
        if (CFStringGetCharacterAtIndex(key, markerLength + i) != CFStringGetCharacterAtIndex(match->bundle, i))
            return;
    }
    match->gain = value;
    match->length = length;
}

// Called under the control lock. Return the attribution transition for logging after unlocking.
static int PublishClientGain(size_t slot, Float32 pending, Boolean newClient, Boolean startPending) {
    CFNumberRef value = NULL;
    if (gGainTable) {
        CFStringRef client = gClients[slot].attributedClient;
        CFStringRef bundle = gClients[slot].bundleID;
        if (client) value = CFDictionaryGetValue(gGainTable, client);
        if (!value && bundle) value = CFDictionaryGetValue(gGainTable, bundle);
        if (!value && bundle && !CFStringHasPrefix(bundle, CFSTR("com.apple.WebKit."))) {
            SoundPrefixMatch match = { .bundle = bundle };
            CFDictionaryApplyFunction(gGainTable, MatchSoundPrefix, &match);
            value = match.gain;
        }
    }
    Float32 gain = pending;
    if (value) CFNumberGetValue(value, kCFNumberFloat32Type, &gain);
    const UInt64 state = SoundClientGain(gClients[slot].id, gain);
    if (newClient) {
        UInt64 applied = startPending ? SoundClientGain(gClients[slot].id, pending) : state;
        atomic_store_explicit(&gClients[slot].applied, applied, memory_order_relaxed);
    }
    atomic_store_explicit(&gClients[slot].target, state, memory_order_release);
    Boolean resolved = value != NULL;
    int change = newClient || resolved != gClients[slot].resolved ? (resolved ? 1 : -1) : 0;
    if (change) gClients[slot].resolvedAt = resolved ? mach_absolute_time() : 0;
    gClients[slot].resolved = resolved;
    return change;
}

typedef struct {
    Boolean valid;
    Float32 minimum;
} SoundGainValidation;

static void ValidateGain(const void* key, const void* value, void* context) {
    SoundGainValidation* validation = context;
    Float32 gain;
    if (CFGetTypeID(key) != CFStringGetTypeID() || CFGetTypeID(value) != CFNumberGetTypeID() ||
        !CFNumberGetValue(value, kCFNumberFloat32Type, &gain) || !isfinite(gain) || gain < 0 || gain > 1) {
        validation->valid = false;
    } else {
        validation->minimum = fminf(validation->minimum, gain);
    }
}

static void LogClientGain(UInt32 id, int transition) {
    if (transition < 0) os_log(gSoundLog, "sound route gain-pending client=%{public}u", id);
    if (transition > 0) os_log(gSoundLog, "sound route gain-resolved client=%{public}u", id);
}

static OSStatus SetGainTable(CFPropertyListRef value) {
    if (!value || CFGetTypeID(value) != CFDictionaryGetTypeID()) return kAudioHardwareIllegalOperationError;
    CFDictionaryRef table = value;
    CFIndex count = CFDictionaryGetCount(table);
    SoundGainValidation validation = { .valid = true, .minimum = 1 };
    CFDictionaryApplyFunction(table, ValidateGain, &validation);
    if (!validation.valid) return kAudioHardwareIllegalOperationError;
    // An old sender can exceed the table limit. Apply its new ceiling to everyone instead of
    // leaving obsolete exact gains in place or taking a partial table as authoritative.
    CFDictionaryRef next = count && count <= kSoundMaxGains ? CFDictionaryCreateCopy(NULL, table) : NULL;
    if (count > kSoundMaxGains) {
        os_log(gSoundLog, "sound route gain-pending table overflow entries=%{public}ld", count);
    }
    UInt32 ids[kSoundClientCount] = {0};
    int transitions[kSoundClientCount] = {0};
    pthread_mutex_lock(&gMutex);
    CFDictionaryRef previous = gGainTable;
    gGainTable = next;
    Float32 pending = count ? validation.minimum : PendingSoundGain();
    if (pending < PendingSoundGain()) {
        atomic_store_explicit(&gPendingGainBits, SoundGainBits(pending), memory_order_relaxed);
    }
    for (size_t i = 0; i < kSoundClientCount; i++) {
        ids[i] = gClients[i].id;
        if (ids[i]) transitions[i] = PublishClientGain(i, pending, false, false);
    }
    atomic_store_explicit(&gPendingGainBits, SoundGainBits(pending), memory_order_relaxed);
    pthread_mutex_unlock(&gMutex);
    if (previous) CFRelease(previous);
    for (size_t i = 0; i < kSoundClientCount; i++) LogClientGain(ids[i], transitions[i]);
    return noErr;
}

static int RegisterSoundClient(size_t slot, UInt32 id, pid_t pid, CFStringRef bundle, CFStringRef key, Boolean promoted) {
    gClients[slot].id = id;
    gClients[slot].pid = pid;
    gClients[slot].bundleID = bundle;
    gClients[slot].attributedClient = key;
    gClients[slot].registeredAt = mach_absolute_time();
    atomic_store_explicit(&gClients[slot].firstOutputAt, 0, memory_order_relaxed);
    PublishSoundCall(slot);
    return PublishClientGain(slot, PendingSoundGain(), true, promoted);
}

static void AddSoundClient(const AudioServerPlugInClientInfo* client) {
    CFStringRef bundle = client->mBundleID && CFStringGetLength(client->mBundleID) > 0
        ? CFRetain(client->mBundleID) : NULL;
    CFStringRef key = NULL;
    if (client->mProcessID > 0) {
        key = bundle
            ? CFStringCreateWithFormat(NULL, NULL, CFSTR(":pid:%d:%@"), client->mProcessID, bundle)
            : CFStringCreateWithFormat(NULL, NULL, CFSTR(":pid:%d"), client->mProcessID);
    }
    SoundOverflowClient* overflow = malloc(sizeof(*overflow));
    size_t freeSlot = kSoundClientCount;
    Boolean duplicate = false;
    Boolean queued = false;
    int transition = 0;
    pthread_mutex_lock(&gMutex);
    for (size_t i = 0; i < kSoundClientCount; i++) {
        if (gClients[i].id == client->mClientID) { duplicate = true; break; }
        if (!gClients[i].id && freeSlot == kSoundClientCount) freeSlot = i;
    }
    for (SoundOverflowClient* entry = gOverflowHead; entry && !duplicate; entry = entry->next) {
        duplicate = entry->id == client->mClientID;
    }
    if (!duplicate && freeSlot < kSoundClientCount) {
        transition = RegisterSoundClient(freeSlot, client->mClientID, client->mProcessID, bundle, key, false);
    } else if (!duplicate && overflow && gOverflowCount < kSoundMaxOverflowClients) {
        *overflow = (SoundOverflowClient){ .id = client->mClientID, .pid = client->mProcessID, .bundle = bundle, .key = key };
        if (gOverflowTail) gOverflowTail->next = overflow;
        else gOverflowHead = overflow;
        gOverflowTail = overflow;
        gOverflowCount++;
        queued = true;
    }
    pthread_mutex_unlock(&gMutex);
    if (!queued) free(overflow);
    if (duplicate || (freeSlot == kSoundClientCount && !queued)) {
        if (bundle) CFRelease(bundle);
        if (key) CFRelease(key);
    }
    if (queued || (!duplicate && freeSlot == kSoundClientCount)) {
        os_log(gSoundLog, "sound route gain-pending untracked client=%{public}u", client->mClientID);
    } else {
        LogClientGain(client->mClientID, transition);
    }
}

static SoundOverflowClient* DetachOverflowClient(SoundOverflowClient* previous, SoundOverflowClient* entry) {
    if (previous) previous->next = entry->next;
    else gOverflowHead = entry->next;
    if (gOverflowTail == entry) gOverflowTail = previous;
    gOverflowCount--;
    return entry;
}

static void RemoveSoundClient(UInt32 id) {
    CFStringRef bundle = NULL;
    CFStringRef key = NULL;
    SoundOverflowClient* detached = NULL;
    UInt32 promotedID = 0;
    int transition = 0;
    size_t removed = kSoundClientCount;
    pthread_mutex_lock(&gMutex);
    for (size_t i = 0; i < kSoundClientCount; i++) {
        if (gClients[i].id != id) continue;
        atomic_store_explicit(&gClients[i].target, 0, memory_order_release);
        atomic_store_explicit(&gClients[i].callRoute, 0, memory_order_release);
        ReleaseSoundCall(id);
        bundle = gClients[i].bundleID;
        key = gClients[i].attributedClient;
        gClients[i].bundleID = gClients[i].attributedClient = NULL;
        gClients[i].id = 0;
        removed = i;
        break;
    }
    if (removed < kSoundClientCount && gOverflowHead) {
        detached = DetachOverflowClient(NULL, gOverflowHead);
        promotedID = detached->id;
        transition = RegisterSoundClient(removed, detached->id, detached->pid, detached->bundle, detached->key, true);
    } else if (removed == kSoundClientCount) {
        SoundOverflowClient* previous = NULL;
        for (SoundOverflowClient* entry = gOverflowHead; entry; entry = entry->next) {
            if (entry->id == id) {
                detached = DetachOverflowClient(previous, entry);
                bundle = detached->bundle;
                key = detached->key;
                break;
            }
            previous = entry;
        }
    }
    pthread_mutex_unlock(&gMutex);
    if (bundle) CFRelease(bundle);
    if (key) CFRelease(key);
    free(detached);
    LogClientGain(promotedID, transition);
}

static UInt32 ApplySoundGain(UInt32 id, Float32* buffer, UInt32 frames) {
    Float32 target = PendingSoundGain();
    Float32 gain = target;
    size_t slot = kSoundClientCount;
    UInt64 applied = 0;
    if (id) {
        for (size_t i = 0; i < kSoundClientCount; i++) {
            UInt64 state = atomic_load_explicit(&gClients[i].target, memory_order_acquire);
            if ((UInt32)(state >> 32) != id) continue;
            slot = i;
            target = SoundGainFromBits((UInt32)state);
            applied = atomic_load_explicit(&gClients[i].applied, memory_order_relaxed);
            gain = (UInt32)(applied >> 32) == id ? SoundGainFromBits((UInt32)applied) : PendingSoundGain();
            break;
        }
    }
    // Attenuation and mute take effect immediately. Only rises are interpolated.
    gain = fminf(gain, target);
    if (gain < target) {
        Float32 step = 1.0f / atomic_load_explicit(&gGainRampFrames, memory_order_relaxed);
        for (size_t frame = 0; frame < frames; frame++) {
            gain = fminf(target, gain + step);
            buffer[frame * kChannels] *= gain;
            buffer[frame * kChannels + 1] *= gain;
        }
    } else if (gain == 0) {
        memset(buffer, 0, (size_t)frames * kChannels * sizeof(Float32));
    } else if (gain < 1) {
        for (size_t i = 0; i < (size_t)frames * kChannels; i++) buffer[i] *= gain;
    }
    if (slot != kSoundClientCount) {
        if (!atomic_load_explicit(&gClients[slot].firstOutputAt, memory_order_relaxed)) {
            UInt64 first = 0;
            atomic_compare_exchange_strong_explicit(&gClients[slot].firstOutputAt, &first, mach_absolute_time(),
                                                    memory_order_relaxed, memory_order_relaxed);
        }
        atomic_compare_exchange_strong_explicit(&gClients[slot].applied, &applied, SoundClientGain(id, gain),
                                                memory_order_relaxed, memory_order_relaxed);
        UInt64 call = atomic_load_explicit(&gClients[slot].callRoute, memory_order_acquire);
        if ((UInt32)(call >> 32) == id) return (UInt32)call;
    }
    return 0;
}

// The QA probe fetches these timing events from the control plane. The audio callback never logs.
static CFArrayRef CopySoundDiagnostics(void) {
    enum { columns = 5 };
    SInt64 rows[kSoundClientCount][columns];
    size_t count = 0;
    pthread_mutex_lock(&gMutex);
    for (size_t i = 0; i < kSoundClientCount; i++) {
        if (!gClients[i].id) continue;
        rows[count][0] = gClients[i].pid;
        rows[count][1] = gClients[i].id;
        rows[count][2] = (SInt64)gClients[i].registeredAt;
        rows[count][3] = (SInt64)atomic_load_explicit(&gClients[i].firstOutputAt, memory_order_relaxed);
        rows[count][4] = (SInt64)gClients[i].resolvedAt;
        count++;
    }
    pthread_mutex_unlock(&gMutex);
    CFMutableArrayRef result = CFArrayCreateMutable(NULL, (CFIndex)count + 1, &kCFTypeArrayCallBacks);
    if (!result) return NULL;
    for (size_t i = 0; i < count; i++) {
        CFMutableArrayRef row = CFArrayCreateMutable(NULL, columns, &kCFTypeArrayCallBacks);
        if (!row) break;
        for (size_t j = 0; j < columns; j++) {
            CFNumberRef number = CFNumberCreate(NULL, kCFNumberSInt64Type, &rows[i][j]);
            if (!number) break;
            CFArrayAppendValue(row, number);
            CFRelease(number);
        }
        if (CFArrayGetCount(row) == columns) CFArrayAppendValue(result, row);
        CFRelease(row);
    }
    // The tagged four-column row is ignored by older probes, which read only five-column client rows.
    SInt64 counters[] = {
        -1,
        (SInt64)atomic_load_explicit(&gReadUnderflowFrames, memory_order_relaxed),
        (SInt64)atomic_load_explicit(&gReadOverflowFrames, memory_order_relaxed),
        (SInt64)atomic_load_explicit(&gIOLifecycleContentions, memory_order_relaxed),
    };
    CFMutableArrayRef row = CFArrayCreateMutable(NULL, 4, &kCFTypeArrayCallBacks);
    if (!row) { CFRelease(result); return NULL; }
    for (size_t i = 0; i < 4; i++) {
        CFNumberRef number = CFNumberCreate(NULL, kCFNumberSInt64Type, &counters[i]);
        if (!number) { CFRelease(row); CFRelease(result); return NULL; }
        CFArrayAppendValue(row, number);
        CFRelease(number);
    }
    CFArrayAppendValue(result, row);
    CFRelease(row);
    AppendSoundExportDiagnostics(result);
    return result;
}
