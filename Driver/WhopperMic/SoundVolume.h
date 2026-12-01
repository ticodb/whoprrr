// Sound's native controls mirror the physical device. No gain is applied here.
enum { kObjectID_Volume = 5, kObjectID_Mute = 6, kSoundVolumeState = 'wsvc' };
static const Float32 kMinControlDB = -96;
typedef struct {
    Float32 volume;
    SInt64 mute, volumeRevision, muteRevision;
} SoundVolumeState;

// Negative values mean the physical device does not offer that control.
static SoundVolumeState gSoundVolume = { .volume = -1, .mute = -1 };

static SoundVolumeState ReadSoundVolume(void) {
    pthread_mutex_lock(&gMutex);
    SoundVolumeState state = gSoundVolume;
    pthread_mutex_unlock(&gMutex);
    return state;
}

static void NotifySoundVolume(SoundVolumeState before, SoundVolumeState after) {
    if (!gHost) return;
    if ((before.volume < 0) != (after.volume < 0) || (before.mute < 0) != (after.mute < 0)) {
        const AudioObjectPropertyAddress topology[] = {
            { kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
            { kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain },
            { kAudioObjectPropertyControlList, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
            { kAudioObjectPropertyControlList, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain },
        };
        gHost->PropertiesChanged(gHost, kObjectID_Device, 4, topology);
    }
    if (before.volume != after.volume && after.volume >= 0) {
        const AudioObjectPropertyAddress values[] = {
            { kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
            { kAudioLevelControlPropertyDecibelValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
        };
        gHost->PropertiesChanged(gHost, kObjectID_Volume, 2, values);
    }
    if (before.mute != after.mute && after.mute >= 0) {
        const AudioObjectPropertyAddress value = {
            kAudioBooleanControlPropertyValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
        };
        gHost->PropertiesChanged(gHost, kObjectID_Mute, 1, &value);
    }
    if (before.volumeRevision != after.volumeRevision || before.muteRevision != after.muteRevision) {
        const AudioObjectPropertyAddress request = {
            kSoundVolumeState, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
        };
        gHost->PropertiesChanged(gHost, kObjectID_Device, 1, &request);
    }
}

// Property-list wire format: volume scalar, mute, volume revision, mute revision.
static CFPropertyListRef CopySoundVolume(void) {
    SoundVolumeState state = ReadSoundVolume();
    CFNumberRef values[] = {
        CFNumberCreate(NULL, kCFNumberFloat32Type, &state.volume),
        CFNumberCreate(NULL, kCFNumberSInt64Type, &state.mute),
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
    if (!CFNumberGetValue(values[0], kCFNumberFloat32Type, &next.volume) ||
        !CFNumberGetValue(values[1], kCFNumberSInt64Type, &next.mute) ||
        !CFNumberGetValue(values[2], kCFNumberSInt64Type, &next.volumeRevision) ||
        !CFNumberGetValue(values[3], kCFNumberSInt64Type, &next.muteRevision) ||
        !isfinite(next.volume) || (next.volume != -1 && (next.volume < 0 || next.volume > 1)) ||
        next.mute < -1 || next.mute > 1) {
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
    pthread_mutex_unlock(&gMutex);
    NotifySoundVolume(before, next);
    return noErr;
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
    SoundVolumeState before = gSoundVolume;
    if ((volume && before.volume < 0) || (!volume && before.mute < 0)) {
        pthread_mutex_unlock(&gMutex);
        return kAudioHardwareUnknownPropertyError;
    }
    if (volume && requestedVolume != before.volume) {
        gSoundVolume.volume = requestedVolume;
        gSoundVolume.volumeRevision++;
    } else if (!volume && requestedMute != before.mute) {
        gSoundVolume.mute = requestedMute;
        gSoundVolume.muteRevision++;
    }
    SoundVolumeState after = gSoundVolume;
    pthread_mutex_unlock(&gMutex);
    NotifySoundVolume(before, after);
    return noErr;
}
