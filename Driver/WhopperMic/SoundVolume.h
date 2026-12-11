// Sound's native controls mirror the physical device. No gain is applied here.
enum { kObjectID_Volume = 5, kObjectID_Mute = 6, kSoundVolumeState = 'wsvc' };
static const Float32 kMinControlDB = -96;
// Rate changes carry a sample rate as their action. Reserve the high bit for
// volume topology and use the remaining bits to identify the pending request.
static const UInt64 kSoundVolumeConfigBit = UINT64_C(1) << 63;
typedef struct {
    Float32 volume;
    SInt64 mute;
} SoundVolumeControls;
typedef struct {
    SoundVolumeControls controls;
    SInt64 volumeRevision, muteRevision;
} SoundVolumeState;

// Negative values mean the physical device does not offer that control.
// wsvc tracks the latest physical mirror. Native controls keep a separate
// snapshot so their availability changes only in the host's perform callback.
// All four fields of driver state below are guarded by gMutex.
static SoundVolumeState gSoundVolume = { .controls = { -1, -1 } };
static SoundVolumeControls gPublishedSoundVolume = { -1, -1 };
static UInt64 gNextSoundVolumeConfig;
static UInt64 gPendingSoundVolumeConfig;

static SoundVolumeControls ReadSoundVolumeControls(void) {
    pthread_mutex_lock(&gMutex);
    SoundVolumeControls controls = gPublishedSoundVolume;
    pthread_mutex_unlock(&gMutex);
    return controls;
}

static Boolean IsSoundVolumeConfigChange(UInt64 action) { return (action & kSoundVolumeConfigBit) != 0; }

static Boolean AvailabilityChanged(SoundVolumeControls before, SoundVolumeControls after) {
    return (before.volume < 0) != (after.volume < 0) || (before.mute < 0) != (after.mute < 0);
}

static OSStatus PerformSoundVolumeConfigChange(UInt64 action) {
    pthread_mutex_lock(&gMutex);
    if (action != gPendingSoundVolumeConfig) {
        pthread_mutex_unlock(&gMutex);
        return kAudioHardwareIllegalOperationError;
    }
    // A newer mirror may have replaced or withdrawn the requested controls
    // while HAL was preparing the change. Publish the latest pair together.
    gPublishedSoundVolume = gSoundVolume.controls;
    gPendingSoundVolumeConfig = 0;
    pthread_mutex_unlock(&gMutex);
    return noErr;
}

static void AbortSoundVolumeConfigChange(UInt64 action) {
    pthread_mutex_lock(&gMutex);
    if (action == gPendingSoundVolumeConfig) gPendingSoundVolumeConfig = 0;
    pthread_mutex_unlock(&gMutex);
}

static void NotifySoundVolume(SoundVolumeControls before, SoundVolumeControls after, Boolean requestChanged) {
    if (!gHost) return;
    if (before.volume >= 0 && after.volume >= 0 && before.volume != after.volume) {
        const AudioObjectPropertyAddress values[] = {
            { kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
            { kAudioLevelControlPropertyDecibelValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
        };
        gHost->PropertiesChanged(gHost, kObjectID_Volume, 2, values);
    }
    if (before.mute >= 0 && after.mute >= 0 && before.mute != after.mute) {
        const AudioObjectPropertyAddress value = {
            kAudioBooleanControlPropertyValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
        };
        gHost->PropertiesChanged(gHost, kObjectID_Mute, 1, &value);
    }
    if (requestChanged) {
        const AudioObjectPropertyAddress request = {
            kSoundVolumeState, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
        };
        gHost->PropertiesChanged(gHost, kObjectID_Device, 1, &request);
    }
}

// Property-list wire format: volume scalar, mute, volume revision, mute revision.
static CFPropertyListRef CopySoundVolume(void) {
    pthread_mutex_lock(&gMutex);
    SoundVolumeState state = gSoundVolume;
    pthread_mutex_unlock(&gMutex);
    CFNumberRef values[] = {
        CFNumberCreate(NULL, kCFNumberFloat32Type, &state.controls.volume),
        CFNumberCreate(NULL, kCFNumberSInt64Type, &state.controls.mute),
        CFNumberCreate(NULL, kCFNumberSInt64Type, &state.volumeRevision),
        CFNumberCreate(NULL, kCFNumberSInt64Type, &state.muteRevision),
    };
    CFArrayRef result = NULL;
    if (values[0] && values[1] && values[2] && values[3]) {
        const void* entries[] = { values[0], values[1], values[2], values[3] };
        result = CFArrayCreate(NULL, entries, 4, &kCFTypeArrayCallBacks);
    }
    for (size_t i = 0; i < 4; i++) if (values[i]) CFRelease(values[i]);
    return result;
}

static OSStatus MirrorSoundVolume(CFPropertyListRef list) {
    if (!list || CFGetTypeID(list) != CFArrayGetTypeID() || CFArrayGetCount(list) != 4) {
        return kAudioHardwareIllegalOperationError;
    }
    CFNumberRef values[4];
    for (CFIndex i = 0; i < 4; i++) {
        values[i] = CFArrayGetValueAtIndex(list, i);
        if (CFGetTypeID(values[i]) != CFNumberGetTypeID()) return kAudioHardwareIllegalOperationError;
    }
    SoundVolumeState next;
    if (!CFNumberGetValue(values[0], kCFNumberFloat32Type, &next.controls.volume) ||
        !CFNumberGetValue(values[1], kCFNumberSInt64Type, &next.controls.mute) ||
        !CFNumberGetValue(values[2], kCFNumberSInt64Type, &next.volumeRevision) ||
        !CFNumberGetValue(values[3], kCFNumberSInt64Type, &next.muteRevision) ||
        !isfinite(next.controls.volume) || (next.controls.volume != -1 && (next.controls.volume < 0 || next.controls.volume > 1)) ||
        next.controls.mute < -1 || next.controls.mute > 1) {
        return kAudioHardwareIllegalOperationError;
    }
    pthread_mutex_lock(&gMutex);
    SoundVolumeState before = gSoundVolume;
    // A newer macOS volume key or mute action always wins over stale readback.
    if (next.volumeRevision != before.volumeRevision || next.muteRevision != before.muteRevision) {
        pthread_mutex_unlock(&gMutex);
        return kAudioHardwareNotReadyError;
    }
    gSoundVolume = next;
    SoundVolumeControls oldControls = gPublishedSoundVolume;
    if (oldControls.volume >= 0 && next.controls.volume >= 0) gPublishedSoundVolume.volume = next.controls.volume;
    if (oldControls.mute >= 0 && next.controls.mute >= 0) gPublishedSoundVolume.mute = next.controls.mute;
    SoundVolumeControls newControls = gPublishedSoundVolume;
    UInt64 action = 0;
    // A rejected or aborted request leaves the published set behind the mirror.
    // A later mirror can ask again without a timer or a second pending request.
    if (gHost && !gPendingSoundVolumeConfig && AvailabilityChanged(newControls, next.controls)) {
        action = kSoundVolumeConfigBit | ++gNextSoundVolumeConfig;
        gPendingSoundVolumeConfig = action;
    }
    pthread_mutex_unlock(&gMutex);
    NotifySoundVolume(oldControls, newControls, false);
    if (!action) return noErr;

    // The host is allowed to call perform or abort synchronously.
    OSStatus status = RequestDeviceChange(action);
    if (status != noErr) AbortSoundVolumeConfigChange(action);
    return status;
}

static Float32 SoundScalarToDB(Float32 v) { return v > 0 ? fmaxf(kMinControlDB, 20 * log10f(v)) : kMinControlDB; }
static Float32 SoundDBToScalar(Float32 v) { return v <= kMinControlDB ? 0 : powf(10, fminf(v, 0) / 20); }

static OSStatus RequestSoundVolume(AudioObjectID object, AudioObjectPropertySelector property, UInt32 size, const void* data) {
    const Boolean volume = object == kObjectID_Volume;
    if ((volume && property != kAudioLevelControlPropertyScalarValue && property != kAudioLevelControlPropertyDecibelValue) ||
        (!volume && property != kAudioBooleanControlPropertyValue)) return kAudioHardwareUnknownPropertyError;
    if (size != (volume ? sizeof(Float32) : sizeof(UInt32))) return kAudioHardwareBadPropertySizeError;
    Float32 requestedVolume = 0;
    UInt32 requestedMute = 0;
    if (volume) {
        requestedVolume = *(const Float32*)data;
        if (!isfinite(requestedVolume)) return kAudioHardwareIllegalOperationError;
        requestedVolume = property == kAudioLevelControlPropertyDecibelValue
            ? SoundDBToScalar(requestedVolume) : fminf(fmaxf(0, requestedVolume), 1);
    } else {
        requestedMute = *(const UInt32*)data;
        if (requestedMute > 1) return kAudioHardwareIllegalOperationError;
    }
    pthread_mutex_lock(&gMutex);
    SoundVolumeControls before = gPublishedSoundVolume;
    if (volume ? before.volume < 0 : before.mute < 0) {
        pthread_mutex_unlock(&gMutex);
        return kAudioHardwareUnknownPropertyError;
    }
    if (volume ? gSoundVolume.controls.volume < 0 : gSoundVolume.controls.mute < 0) {
        pthread_mutex_unlock(&gMutex);
        return kAudioHardwareNotReadyError;
    }
    Boolean changed = volume ? requestedVolume != before.volume : requestedMute != before.mute;
    if (changed && volume) {
        gPublishedSoundVolume.volume = gSoundVolume.controls.volume = requestedVolume;
        gSoundVolume.volumeRevision++;
    } else if (changed) {
        gPublishedSoundVolume.mute = gSoundVolume.controls.mute = requestedMute;
        gSoundVolume.muteRevision++;
    }
    SoundVolumeControls after = gPublishedSoundVolume;
    pthread_mutex_unlock(&gMutex);
    NotifySoundVolume(before, after, changed);
    return noErr;
}
