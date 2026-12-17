// Loads WhopperMic.driver like coreaudiod would (CFPlugIn), with a fake host, and checks its behaviour.
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <stdio.h>
#include <string.h>
#include <math.h>
#include <mach/mach_time.h>
#include <unistd.h>
#include <errno.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <sys/mman.h>
#include "../../Sources/CMixerDSP/include/SoundRingLayout.h"

static int failures = 0;
#define CHECK(c, msg) do { if (c) printf("PASS %s\n", msg); else { printf("FAIL %s\n", msg); failures++; } } while (0)

static AudioServerPlugInDriverRef drv;
static AudioServerPlugInDriverInterface* I;
static AudioServerPlugInHostRef hostRef;
static int changeRequests;
static Boolean deferChanges;
static OSStatus nextChangeError;
static unsigned controlValueNotifications, volumeRequestNotifications, topologyNotifications;

typedef struct { AudioObjectID device; UInt64 action; void* info; } PendingChange;
static PendingChange pendingChanges[4];
static size_t pendingChangeCount;

static OSStatus H_PropertiesChanged(AudioServerPlugInHostRef h, AudioObjectID o, UInt32 n, const AudioObjectPropertyAddress* a) {
    (void)h; (void)o;
    for (UInt32 i = 0; i < n; i++) {
        switch (a[i].mSelector) {
        case kAudioObjectPropertyOwnedObjects: case kAudioObjectPropertyControlList: topologyNotifications++; break;
        case kAudioLevelControlPropertyScalarValue: case kAudioBooleanControlPropertyValue: controlValueNotifications++; break;
        case 'wsvc': volumeRequestNotifications++; break;
        }
    }
    return noErr;
}
static OSStatus H_CopyFromStorage(AudioServerPlugInHostRef h, CFStringRef k, CFPropertyListRef* d) { (void)h; (void)k; *d = NULL; return 0; }
static OSStatus H_WriteToStorage(AudioServerPlugInHostRef h, CFStringRef k, CFPropertyListRef d) { (void)h; (void)k; (void)d; return 0; }
static OSStatus H_DeleteFromStorage(AudioServerPlugInHostRef h, CFStringRef k) { (void)h; (void)k; return 0; }
static OSStatus H_RequestChange(AudioServerPlugInHostRef h, AudioObjectID o, UInt64 a, void* i) {
    (void)h;
    changeRequests++;
    if (nextChangeError != noErr) {
        OSStatus status = nextChangeError;
        nextChangeError = noErr;
        return status;
    }
    if (!deferChanges) return I->PerformDeviceConfigurationChange(drv, o, a, i);
    if (pendingChangeCount == sizeof pendingChanges / sizeof pendingChanges[0]) return kAudioHardwareIllegalOperationError;
    pendingChanges[pendingChangeCount++] = (PendingChange){ o, a, i };
    return noErr;
}
static AudioServerPlugInHostInterface hostIface = { H_PropertiesChanged, H_CopyFromStorage, H_WriteToStorage, H_DeleteFromStorage, H_RequestChange };

static OSStatus finishChange(size_t index, Boolean abort) {
    if (index >= pendingChangeCount) return kAudioHardwareIllegalOperationError;
    PendingChange change = pendingChanges[index];
    pendingChangeCount--;
    memmove(&pendingChanges[index], &pendingChanges[index + 1], (pendingChangeCount - index) * sizeof change);
    return abort ? I->AbortDeviceConfigurationChange(drv, change.device, change.action, change.info)
                 : I->PerformDeviceConfigurationChange(drv, change.device, change.action, change.info);
}

static OSStatus get(AudioObjectID o, AudioObjectPropertySelector sel, AudioObjectPropertyScope scope, UInt32 qs, const void* q, void* out, UInt32 cap, UInt32* got) {
    AudioObjectPropertyAddress a = { sel, scope, kAudioObjectPropertyElementMain };
    UInt32 size = 0;
    OSStatus st = I->GetPropertyDataSize(drv, o, 0, &a, qs, q, &size);
    if (st) return st;
    if (size > cap) return kAudioHardwareBadPropertySizeError;
    st = I->GetPropertyData(drv, o, 0, &a, qs, q, cap, &size, out);
    if (got) *got = size;
    return st;
}

static int cfEq(CFStringRef s, const char* c) { CFStringRef t = CFStringCreateWithCString(NULL, c, kCFStringEncodingUTF8); int r = CFEqual(s, t); CFRelease(t); return r; }

static OSStatus setGainForKey(AudioObjectID device, CFStringRef gainKey, Float32 gain) {
    const void* key = gainKey;
    CFNumberRef level = CFNumberCreate(NULL, kCFNumberFloat32Type, &gain);
    const void* value = level;
    CFPropertyListRef table = CFDictionaryCreate(NULL, &key, &value, 1,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    AudioObjectPropertyAddress address = { 'wsgn', kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    OSStatus status = I->SetPropertyData(drv, device, 0, &address, 0, NULL, sizeof table, &table);
    CFRelease(table);
    CFRelease(level);
    return status;
}

static OSStatus setGain(AudioObjectID device, Float32 gain) {
    return setGainForKey(device, CFSTR("test.whoprrr.player"), gain);
}

static OSStatus setProperty(AudioObjectID object, AudioObjectPropertySelector selector, UInt32 size, const void* value) {
    AudioObjectPropertyAddress address = { selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    return I->SetPropertyData(drv, object, 0, &address, 0, NULL, size, value);
}

static OSStatus mirrorVolume(AudioObjectID device, Float32 scalar, SInt64 mute, SInt64 volumeRev, SInt64 muteRev) {
    const void* values[] = {
        CFNumberCreate(NULL, kCFNumberFloat32Type, &scalar),
        CFNumberCreate(NULL, kCFNumberSInt64Type, &mute),
        CFNumberCreate(NULL, kCFNumberSInt64Type, &volumeRev),
        CFNumberCreate(NULL, kCFNumberSInt64Type, &muteRev),
    };
    CFArrayRef state = CFArrayCreate(NULL, values, 4, &kCFTypeArrayCallBacks);
    OSStatus status = setProperty(device, 'wsvc', sizeof state, &state);
    CFRelease(state);
    for (size_t i = 0; i < 4; i++) CFRelease(values[i]);
    return status;
}

static void checkVolumeState(AudioObjectID device, Float32 scalar, SInt64 mute, SInt64 volumeRev, SInt64 muteRev, const char* message) {
    CFArrayRef state = NULL;
    OSStatus status = get(device, 'wsvc', kAudioObjectPropertyScopeGlobal, 0, NULL, &state, sizeof state, NULL);
    Float32 actualScalar = -2;
    SInt64 actualMute = -2, actualVolumeRev = -1, actualMuteRev = -1;
    if (status == noErr && state && CFArrayGetCount(state) == 4) {
        CFNumberGetValue(CFArrayGetValueAtIndex(state, 0), kCFNumberFloat32Type, &actualScalar);
        CFNumberGetValue(CFArrayGetValueAtIndex(state, 1), kCFNumberSInt64Type, &actualMute);
        CFNumberGetValue(CFArrayGetValueAtIndex(state, 2), kCFNumberSInt64Type, &actualVolumeRev);
        CFNumberGetValue(CFArrayGetValueAtIndex(state, 3), kCFNumberSInt64Type, &actualMuteRev);
    }
    CHECK(actualScalar == scalar && actualMute == mute && actualVolumeRev == volumeRev && actualMuteRev == muteRev, message);
    if (state) CFRelease(state);
}

static Boolean listsControl(AudioObjectID device, AudioObjectPropertySelector selector,
                            AudioObjectPropertyScope scope, AudioObjectID control) {
    AudioObjectID ids[5] = {0};
    UInt32 size = 0;
    if (get(device, selector, scope, 0, NULL, ids, sizeof ids, &size) != noErr) return false;
    for (size_t i = 0; i < size / sizeof ids[0]; i++) if (ids[i] == control) return true;
    return false;
}

static Boolean controlAvailability(AudioObjectID device, AudioObjectID control,
                                   AudioObjectPropertySelector valueSelector, Boolean expected) {
    AudioObjectPropertyAddress value = { valueSelector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    Boolean present = I->HasProperty(drv, control, 0, &value);
    return present == expected &&
        listsControl(device, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal, control) == expected &&
        listsControl(device, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeOutput, control) == expected &&
        listsControl(device, kAudioObjectPropertyControlList, kAudioObjectPropertyScopeGlobal, control) == expected &&
        listsControl(device, kAudioObjectPropertyControlList, kAudioObjectPropertyScopeOutput, control) == expected;
}

static void checkNativeAvailability(AudioObjectID device, Boolean volume, Boolean mute, const char* message) {
    CHECK(controlAvailability(device, 5, kAudioLevelControlPropertyScalarValue, volume) &&
          controlAvailability(device, 6, kAudioBooleanControlPropertyValue, mute), message);
}

static void testSoundControlConfiguration(AudioObjectID device) {
    deferChanges = true;
    unsigned topologyBefore = topologyNotifications;
    unsigned valueBefore = controlValueNotifications;
    CHECK(mirrorVolume(device, 0.45f, 1, 0, 0) == noErr && pendingChangeCount == 1,
          "availability requests a host configuration change");
    checkNativeAvailability(device, false, false, "controls stay absent until the host performs the change");
    checkVolumeState(device, 0.45f, 1, 0, 0, "the bridge can read its latest mirror while configuration is pending");
    CHECK(mirrorVolume(device, 0.4f, 0, 0, 0) == noErr && pendingChangeCount == 1 &&
          controlValueNotifications == valueBefore, "a value mirror while pending sends no notification for unpublished controls");
    Float64 rate = 44100;
    CHECK(setProperty(device, kAudioDevicePropertyNominalSampleRate, sizeof rate, &rate) == noErr &&
          pendingChangeCount == 2 && pendingChanges[0].action != pendingChanges[1].action,
          "controls and rate can be pending with distinct host actions");
    CHECK(finishChange(1, false) == noErr, "performs the pending rate before the controls");
    rate = 0;
    CHECK(get(device, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal,
              0, NULL, &rate, sizeof rate, NULL) == noErr && rate == 44100, "the rate change still updates sample rate");
    checkNativeAvailability(device, false, false, "rate change does not publish pending controls");
    CHECK(finishChange(0, false) == noErr, "performs the pending control change");
    checkNativeAvailability(device, true, true, "perform publishes both native control objects");
    Float32 level = 0;
    CHECK(get(5, kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal,
              0, NULL, &level, sizeof level, NULL) == noErr && level == 0.4f,
          "a deferred perform publishes the latest mirrored value");

    CHECK(mirrorVolume(device, -1, 0, 0, 0) == noErr && pendingChangeCount == 1, "requests removal of volume only");
    checkNativeAvailability(device, true, true, "pending removal keeps both existing controls callable");
    UInt64 aborted = pendingChanges[0].action;
    CHECK(finishChange(0, true) == noErr, "host can abort a pending control change");
    checkNativeAvailability(device, true, true, "abort keeps the old control set");
    int requests = changeRequests;
    CHECK(mirrorVolume(device, -1, 0, 0, 0) == noErr && pendingChangeCount == 1 &&
          changeRequests == requests + 1 && finishChange(0, false) == noErr,
          "the same mirror retries and performs after an abort");
    checkNativeAvailability(device, false, true, "publish the mute-only set after the retry");

    nextChangeError = kAudioHardwareIllegalOperationError;
    CHECK(mirrorVolume(device, 0.4f, 1, 0, 0) == kAudioHardwareIllegalOperationError && pendingChangeCount == 0,
          "reports a failed host request without leaving a pending change");
    checkNativeAvailability(device, false, true, "a rejected request keeps the old control set");
    requests = changeRequests;
    CHECK(mirrorVolume(device, 0.4f, 1, 0, 0) == noErr && pendingChangeCount == 1 &&
          changeRequests == requests + 1, "the same mirror retries after a failed request");
    CHECK(mirrorVolume(device, 0.4f, 1, 0, 0) == noErr && pendingChangeCount == 1 &&
          changeRequests == requests + 1, "another mirror while pending issues no duplicate request");
    CHECK(finishChange(0, false) == noErr, "host performs the retry after a failed request");
    checkNativeAvailability(device, true, true, "publish both controls after the successful retry");
    requests = changeRequests;
    CHECK(mirrorVolume(device, 0.35f, 0, 0, 0) == noErr && pendingChangeCount == 0 && changeRequests == requests,
          "a mirror matching the published set needs no configuration change");
    CHECK(mirrorVolume(device, -1, -1, 0, 0) == noErr && pendingChangeCount == 1 &&
          mirrorVolume(device, 0.5f, 0, 0, 0) == noErr && pendingChangeCount == 1,
          "a rapid detach and reattach coalesce into the pending change");
    CHECK(I->PerformDeviceConfigurationChange(drv, device, aborted, NULL) != noErr &&
          finishChange(0, false) == noErr, "a stale perform cannot consume a newer request");
    checkNativeAvailability(device, true, true, "the coalesced change keeps the controls from the newer mirror");

    CHECK(mirrorVolume(device, -1, -1, 0, 0) == noErr &&
          mirrorVolume(device, -1, 0, 0, 0) == noErr && pendingChangeCount == 1,
          "a newer availability mirror can retain one of the controls");
    rate = 48000;
    CHECK(setProperty(device, kAudioDevicePropertyNominalSampleRate, sizeof rate, &rate) == noErr &&
          pendingChangeCount == 2 && finishChange(0, false) == noErr, "controls can also perform before a pending rate");
    checkNativeAvailability(device, false, true, "only the final mute control remains");
    CHECK(finishChange(0, false) == noErr && pendingChangeCount == 0, "the pending rate can still perform afterward");
    CHECK(mirrorVolume(device, -1, -1, 0, 0) == noErr && finishChange(0, false) == noErr,
          "host can remove the last control");
    checkNativeAvailability(device, false, false, "the fixed output exposes neither control");
    CHECK(topologyNotifications == topologyBefore, "control topology changes never use PropertiesChanged");
    deferChanges = false;
}

static void testNativeControls(AudioObjectID device, AudioObjectID output) {
    AudioObjectID controls[2] = {0};
    UInt32 size = 0;
    const AudioObjectPropertySelector list = kAudioObjectPropertyControlList;
    OSStatus status = get(device, list, kAudioObjectPropertyScopeGlobal, 0, NULL, controls, sizeof controls, &size);
    CHECK(status == noErr && size == 0, "does not invent volume or mute controls for a fixed output");
    CHECK(mirrorVolume(device, 0.35f, 1, 0, 0) == noErr, "mirrors physical startup volume and mute");
    status = get(device, list, kAudioObjectPropertyScopeGlobal, 0, NULL, controls, sizeof controls, &size);
    CHECK(status == noErr && size == sizeof controls && controls[0] != controls[1], "advertises two native output controls");
    AudioClassID volumeClass = 0, muteClass = 0;
    get(controls[0], kAudioObjectPropertyClass, kAudioObjectPropertyScopeGlobal, 0, NULL, &volumeClass, sizeof volumeClass, NULL);
    get(controls[1], kAudioObjectPropertyClass, kAudioObjectPropertyScopeGlobal, 0, NULL, &muteClass, sizeof muteClass, NULL);
    CHECK(volumeClass == kAudioVolumeControlClassID && muteClass == kAudioMuteControlClassID, "uses native HAL control classes");
    Float32 scalar = 0;
    UInt32 mute = 0;
    OSStatus volumeStatus = get(controls[0], kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal,
                                0, NULL, &scalar, sizeof scalar, NULL);
    OSStatus muteStatus = get(controls[1], kAudioBooleanControlPropertyValue, kAudioObjectPropertyScopeGlobal,
                              0, NULL, &mute, sizeof mute, NULL);
    CHECK(volumeStatus == noErr && muteStatus == noErr && scalar == 0.35f && mute == 1,
          "native control values start at the physical device's values");
    checkVolumeState(device, 0.35f, 1, 0, 0, "mirroring never issues a hardware request");

    CHECK(setGainForKey(device, CFSTR("@pending"), 1) == noErr, "arms unity when there are no saved adjustments");
    AudioServerPlugInIOCycleInfo cycle = {0};
    Float32 samples[] = {0.8f, -0.8f};
    I->DoIOOperation(drv, device, output, 1, kAudioServerPlugInIOOperationProcessOutput, 1, &cycle, samples, NULL);
    CHECK(samples[0] == 0.8f && samples[1] == -0.8f, "virtual master volume and mute never apply digital gain");

    int configurations = changeRequests;
    unsigned valueNotifies = controlValueNotifications, requests = volumeRequestNotifications;
    scalar = 0.2f;
    CHECK(setProperty(controls[0], kAudioLevelControlPropertyScalarValue, sizeof scalar, &scalar) == noErr, "accepts a native volume change");
    checkVolumeState(device, 0.2f, 1, 1, 0, "volume changes leave mute alone");
    CHECK(mirrorVolume(device, 0.35f, 1, 0, 0) == kAudioHardwareNotReadyError, "stale physical readback cannot overwrite a macOS request");
    mute = 0;
    CHECK(setProperty(controls[1], kAudioBooleanControlPropertyValue, sizeof mute, &mute) == noErr, "accepts a native mute change");
    checkVolumeState(device, 0.2f, 0, 1, 1, "mute changes leave volume alone");
    CHECK(mirrorVolume(device, 0.19f, 0, 1, 1) == noErr, "accepts physical readback for the latest request");
    checkVolumeState(device, 0.19f, 0, 1, 1, "hardware adjustments are displayed without creating a feedback loop");
    CHECK(changeRequests == configurations && controlValueNotifications == valueNotifies + 3 &&
          volumeRequestNotifications == requests + 2, "ordinary values and revisions notify without reconfiguring");
    CHECK(mirrorVolume(device, -1, -1, 1, 1) == noErr, "can return to a fixed-output device");
    status = get(device, list, kAudioObjectPropertyScopeGlobal, 0, NULL, controls, sizeof controls, &size);
    CHECK(status == noErr && size == 0, "removes controls when the physical device has none");
}

static Boolean readSoundIOCounters(AudioObjectID device, SInt64 counters[3]) {
    CFArrayRef diagnostics = NULL;
    OSStatus status = get(device, 'wsdg', kAudioObjectPropertyScopeGlobal, 0, NULL, &diagnostics, sizeof diagnostics, NULL);
    if (status != noErr || !diagnostics) return false;
    Boolean found = false;
    for (CFIndex i = 0; i < CFArrayGetCount(diagnostics); i++) {
        CFArrayRef row = CFArrayGetValueAtIndex(diagnostics, i);
        SInt64 tag = 0;
        if (CFArrayGetCount(row) != 4 ||
            !CFNumberGetValue(CFArrayGetValueAtIndex(row, 0), kCFNumberSInt64Type, &tag) || tag != -1) continue;
        found = true;
        for (size_t j = 0; j < 3; j++) {
            found &= CFNumberGetValue(CFArrayGetValueAtIndex(row, (CFIndex)j + 1), kCFNumberSInt64Type, &counters[j]);
        }
        break;
    }
    CFRelease(diagnostics);
    return found;
}

static void testSoundReadbackCounters(AudioObjectID device, AudioObjectID input, AudioObjectID output) {
    SInt64 before[3] = {0}, after[3] = {0};
    CHECK(readSoundIOCounters(device, before), "Sound publishes IO counters alongside client timing rows");
    AudioServerPlugInIOCycleInfo cycle = {0};
    cycle.mOutputTime.mSampleTime = 200000 + 16384;
    Float32 written[] = {0.4f, -0.4f, 0, 0};
    Float32 capture[4] = {0};
    I->DoIOOperation(drv, device, output, 1, kAudioServerPlugInIOOperationWriteMix, 2, &cycle, written, NULL);
    cycle.mInputTime.mSampleTime = 200000;
    I->DoIOOperation(drv, device, input, 1, kAudioServerPlugInIOOperationReadInput, 1, &cycle, capture, NULL);
    CHECK(capture[0] == 0 && capture[1] == 0, "an overwritten readback frame is silent");
    cycle.mInputTime.mSampleTime = cycle.mOutputTime.mSampleTime;
    I->DoIOOperation(drv, device, input, 1, kAudioServerPlugInIOOperationReadInput, 2, &cycle, capture, NULL);
    CHECK(memcmp(written, capture, sizeof(written)) == 0, "reading stale data never consumes the newer frame");
    cycle.mInputTime.mSampleTime += 2;
    I->DoIOOperation(drv, device, input, 1, kAudioServerPlugInIOOperationReadInput, 1, &cycle, capture, NULL);
    CHECK(capture[0] == 0 && capture[1] == 0, "a read ahead of the writer is silent");
    CHECK(readSoundIOCounters(device, after) && after[0] - before[0] == 1 && after[1] - before[1] == 1,
          "underflow and overflow each count one missing frame and ignore valid silent samples");
    CHECK(after[2] == before[2], "render and readback do not enter the lifecycle lock");
}

static void testSound(AudioObjectID device, AudioObjectID input, AudioObjectID callInput, AudioObjectID output) {
    AudioServerPlugInCustomPropertyInfo custom[7];
    OSStatus status = get(device, kAudioObjectPropertyCustomPropertyInfoList, kAudioObjectPropertyScopeGlobal,
                          0, NULL, &custom, sizeof custom, NULL);
    CHECK(status == noErr && custom[0].mSelector == 'wsgn' && custom[1].mSelector == 'wsvc' && custom[2].mSelector == 'wstm' &&
          custom[3].mSelector == 'wscb' && custom[4].mSelector == 'wsrt' && custom[5].mSelector == 'wsdg' &&
          custom[6].mSelector == 'wsmx' && custom[6].mPropertyDataType == kAudioServerPlugInCustomPropertyDataTypeCFPropertyList &&
          custom[0].mPropertyDataType == kAudioServerPlugInCustomPropertyDataTypeCFPropertyList &&
          custom[1].mPropertyDataType == kAudioServerPlugInCustomPropertyDataTypeCFPropertyList,
          "registers gain, volume and timing for HAL property-list transport");
    AudioServerPlugInIOCycleInfo idle = {0};
    Float32 cold[] = {1, -1};
    I->DoIOOperation(drv, device, output, 0, kAudioServerPlugInIOOperationProcessOutput, 1, &idle, cold, NULL);
    CHECK(cold[0] == 0 && cold[1] == 0, "a cold driver without settings is silent");

    SInt64 values[] = { 1192, 64 };
    const void* timingValues[] = {
        CFNumberCreate(NULL, kCFNumberSInt64Type, &values[0]),
        CFNumberCreate(NULL, kCFNumberSInt64Type, &values[1]),
    };
    CFArrayRef timing = CFArrayCreate(NULL, timingValues, 2, &kCFTypeArrayCallBacks);
    CHECK(setProperty(device, 'wstm', sizeof timing, &timing) == noErr, "accepts output timing");
    UInt32 latency = 0, safety = 0, inputLatency = 1;
    get(device, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput, 0, NULL, &latency, sizeof latency, NULL);
    get(device, kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeOutput, 0, NULL, &safety, sizeof safety, NULL);
    get(device, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeInput, 0, NULL, &inputLatency, sizeof inputLatency, NULL);
    CHECK(latency == 1192 && safety == 64 && inputLatency == 0, "reports measured output latency and safety offset only for output");
    CFRelease(timing);
    CFRelease(timingValues[0]);
    CFRelease(timingValues[1]);
    testSoundControlConfiguration(device);
    testNativeControls(device, output);
    CHECK(setGain(device, 0.25) == noErr, "saved gains can be armed before any player joins");
    CHECK(setGain(device, 2) != noErr, "rejects out-of-range settings");

    AudioServerPlugInClientInfo app = { .mClientID = 10, .mBundleID = CFSTR("test.whoprrr.player") };
    AudioServerPlugInClientInfo other = { .mClientID = 11 };
    I->AddDeviceClient(drv, device, &app);
    I->AddDeviceClient(drv, device, &other);
    AudioServerPlugInIOCycleInfo cycle = {0};
    cycle.mInputTime.mSampleTime = cycle.mOutputTime.mSampleTime = 32000;
    Float32 first[] = {0.8f, -0.8f};
    Float32 second[] = {0.4f, -0.4f};
    I->DoIOOperation(drv, device, output, app.mClientID, kAudioServerPlugInIOOperationProcessOutput, 1, &cycle, first, NULL);
    I->DoIOOperation(drv, device, output, other.mClientID, kAudioServerPlugInIOOperationProcessOutput, 1, &cycle, second, NULL);
    CFArrayRef diagnostics = NULL;
    status = get(device, 'wsdg', kAudioObjectPropertyScopeGlobal, 0, NULL, &diagnostics, sizeof diagnostics, NULL);
    CHECK(status == noErr && diagnostics && CFArrayGetCount(diagnostics) == 4, "diagnostics report both registered clients and both tagged counter rows");
    if (diagnostics) {
        CFArrayRef row = CFArrayGetValueAtIndex(diagnostics, 0);
        SInt64 registered = 0, firstOutput = 0, resolved = 0;
        CFNumberGetValue(CFArrayGetValueAtIndex(row, 2), kCFNumberSInt64Type, &registered);
        CFNumberGetValue(CFArrayGetValueAtIndex(row, 3), kCFNumberSInt64Type, &firstOutput);
        CFNumberGetValue(CFArrayGetValueAtIndex(row, 4), kCFNumberSInt64Type, &resolved);
        CHECK(registered > 0 && resolved >= registered && firstOutput >= resolved, "diagnostics identify gain resolution before first output");
        CFRelease(diagnostics);
    }
    CHECK(first[0] == 0.2f && first[1] == -0.2f, "saved attenuation applies to the first stereo sample");
    CHECK(second[0] == 0.1f && second[1] == -0.1f, "unidentified clients use the lowest gain");
    CHECK(setGain(device, 0) == noErr, "running clients can be adjusted");
    I->DoIOOperation(drv, device, output, app.mClientID, kAudioServerPlugInIOOperationProcessOutput, 1, &cycle, first, NULL);
    CHECK(first[0] == 0 && first[1] == 0, "mute takes effect in the first sample");
    I->RemoveDeviceClient(drv, device, &app);
    AudioServerPlugInClientInfo replacement = { .mClientID = 10 };
    I->AddDeviceClient(drv, device, &replacement);
    I->DoIOOperation(drv, device, output, replacement.mClientID, kAudioServerPlugInIOOperationProcessOutput, 1, &cycle, second, NULL);
    CHECK(second[0] == 0 && second[1] == 0, "a reused HAL client ID uses the pending mute");
    I->RemoveDeviceClient(drv, device, &replacement);
    I->RemoveDeviceClient(drv, device, &other);

    AudioServerPlugInClientInfo cli = { .mClientID = 12, .mProcessID = 345 };
    CHECK(setGainForKey(device, CFSTR("@pending"), 0) == noErr, "arms the pending mute for a new process");
    I->AddDeviceClient(drv, device, &cli);
    Float32 audible[1024];
    for (size_t i = 0; i < 1024; i++) audible[i] = 1;
    I->DoIOOperation(drv, device, output, cli.mClientID, kAudioServerPlugInIOOperationProcessOutput, 512, &cycle, audible, NULL);
    CHECK(audible[0] == 0 && audible[1022] == 0, "a client without a bundle starts pending");
    CHECK(setGainForKey(device, CFSTR(":pid:345"), 1) == noErr, "accepts a PID entry without a bundle");
    for (size_t i = 0; i < 1024; i++) audible[i] = 1;
    I->DoIOOperation(drv, device, output, cli.mClientID, kAudioServerPlugInIOOperationProcessOutput, 512, &cycle, audible, NULL);
    CHECK(audible[0] > 0 && audible[0] < 0.01 && audible[1022] == 1, "the bundleless client ramps up to unity after classification");
    setGainForKey(device, CFSTR(":pid:345"), 0.25);
    audible[0] = audible[1] = 1;
    I->DoIOOperation(drv, device, output, cli.mClientID, kAudioServerPlugInIOOperationProcessOutput, 1, &cycle, audible, NULL);
    CHECK(audible[0] == 0.25f && audible[1] == 0.25f, "a running client's lower ceiling is enforced on the first sample");
    setGainForKey(device, CFSTR(":pid:345"), 0.75);
    audible[0] = audible[1] = 1;
    I->DoIOOperation(drv, device, output, cli.mClientID, kAudioServerPlugInIOOperationProcessOutput, 1, &cycle, audible, NULL);
    Float32 rising = audible[0];
    setGainForKey(device, CFSTR(":pid:345"), 0.85);
    audible[0] = audible[1] = 1;
    I->DoIOOperation(drv, device, output, cli.mClientID, kAudioServerPlugInIOOperationProcessOutput, 1, &cycle, audible, NULL);
    CHECK(rising > 0.25f && rising < 0.26f && audible[0] > rising && audible[0] - rising < 0.01f,
          "successive increases continue the ramp from the previous sample");
    I->RemoveDeviceClient(drv, device, &cli);

    CHECK(setGainForKey(device, CFSTR(":pid:200:com.apple.WebKit.GPU"), 0.25) == noErr,
          "sets a gain for a positively attributed browser helper before it joins");
    AudioServerPlugInClientInfo helper = { .mClientID = 21, .mProcessID = 200, .mBundleID = CFSTR("com.apple.WebKit.GPU") };
    AudioServerPlugInClientInfo unrelated = { .mClientID = 22, .mProcessID = 201, .mBundleID = CFSTR("com.apple.WebKit.GPU") };
    I->AddDeviceClient(drv, device, &helper);
    I->AddDeviceClient(drv, device, &unrelated);
    first[0] = second[0] = 0.8f;
    first[1] = second[1] = -0.8f;
    I->DoIOOperation(drv, device, output, helper.mClientID, kAudioServerPlugInIOOperationProcessOutput, 1, &cycle, first, NULL);
    I->DoIOOperation(drv, device, output, unrelated.mClientID, kAudioServerPlugInIOOperationProcessOutput, 1, &cycle, second, NULL);
    CHECK(first[0] == 0.2f && first[1] == -0.2f, "attributed helper's first sample uses its owner's gain");
    CHECK(second[0] == 0.2f && second[1] == -0.2f, "a different PID with the same bundle remains pending");
    CHECK(setGainForKey(device, CFSTR("@pending"), 0) == noErr, "mutes unresolved clients");
    Float32 rise[1024];
    for (size_t i = 0; i < 1024; i++) rise[i] = 1;
    I->DoIOOperation(drv, device, output, unrelated.mClientID, kAudioServerPlugInIOOperationProcessOutput, 1, &cycle, rise, NULL);
    CHECK(rise[0] == 0, "an unresolved client drops to the new ceiling immediately");
    rise[0] = 1;
    CHECK(setGainForKey(device, CFSTR(":pid:201:com.apple.WebKit.GPU"), 0.8f) == noErr, "resolves a playing helper");
    I->DoIOOperation(drv, device, output, unrelated.mClientID, kAudioServerPlugInIOOperationProcessOutput, 512, &cycle, rise, NULL);
    CHECK(rise[0] > 0 && rise[0] < 0.01f && rise[1022] == 0.8f,
          "rises from silence to the resolved level without overshoot");
    I->RemoveDeviceClient(drv, device, &helper);
    I->RemoveDeviceClient(drv, device, &unrelated);

    CHECK(setGainForKey(device, CFSTR("@prefix:com.chrome."), 0.08f) == noErr, "accepts a browser helper prefix");
    AudioServerPlugInClientInfo chrome = { .mClientID = 23, .mBundleID = CFSTR("com.chrome.helper") };
    I->AddDeviceClient(drv, device, &chrome);
    Float32 browser[] = {1, -1};
    I->DoIOOperation(drv, device, output, chrome.mClientID, kAudioServerPlugInIOOperationProcessOutput, 1, &cycle, browser, NULL);
    CHECK(browser[0] == 0.08f && browser[1] == -0.08f, "a prefix applies before the browser helper's first output");
    I->RemoveDeviceClient(drv, device, &chrome);

    for (UInt32 id = 100; id < 229; id++) {
        AudioServerPlugInClientInfo client = { .mClientID = id, .mBundleID = CFSTR("test.whoprrr.player") };
        I->AddDeviceClient(drv, device, &client);
    }
    CHECK(setGainForKey(device, CFSTR("@pending"), 0.08f) == noErr, "arms gain for a full client table");
    Float32 overflow[] = { 1, -1 };
    I->DoIOOperation(drv, device, output, 228, kAudioServerPlugInIOOperationProcessOutput, 1, &cycle, overflow, NULL);
    CHECK(overflow[0] == 0.08f && overflow[1] == -0.08f, "an overflow client cannot bypass the ceiling");
    CFMutableDictionaryRef oversized = CFDictionaryCreateMutable(NULL, 513, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    Float32 zero = 0;
    CFNumberRef muteLevel = CFNumberCreate(NULL, kCFNumberFloat32Type, &zero);
    for (int n = 0; n < 513; n++) {
        CFStringRef key = CFStringCreateWithFormat(NULL, NULL, CFSTR("test.%d"), n);
        CFDictionarySetValue(oversized, key, muteLevel);
        CFRelease(key);
    }
    CHECK(setProperty(device, 'wsgn', sizeof oversized, &oversized) == noErr, "oversized settings replace the stale table");
    overflow[0] = 1; overflow[1] = -1;
    I->DoIOOperation(drv, device, output, 228, kAudioServerPlugInIOOperationProcessOutput, 1, &cycle, overflow, NULL);
    CHECK(overflow[0] == 0 && overflow[1] == 0, "the overflow table applies its mute immediately");
    CFMutableDictionaryRef promotion = CFDictionaryCreateMutable(NULL, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    Float32 newGain = 0.25f;
    CFNumberRef exactLevel = CFNumberCreate(NULL, kCFNumberFloat32Type, &newGain);
    CFDictionarySetValue(promotion, CFSTR("@pending"), muteLevel);
    CFDictionarySetValue(promotion, CFSTR("test.whoprrr.player"), exactLevel);
    CHECK(setProperty(device, 'wsgn', sizeof promotion, &promotion) == noErr, "restores an exact gain while the client is queued");
    CFRelease(exactLevel);
    CFRelease(promotion);
    AudioServerPlugInClientInfo leaving = { .mClientID = 100 };
    I->RemoveDeviceClient(drv, device, &leaving);
    for (size_t i = 0; i < 1024; i++) rise[i] = 1;
    I->DoIOOperation(drv, device, output, 228, kAudioServerPlugInIOOperationProcessOutput, 512, &cycle, rise, NULL);
    CHECK(rise[0] > 0 && rise[0] < 0.01f && rise[1022] == 0.25f, "a queued client ramps to its gain when a slot becomes free");
    CFRelease(muteLevel);
    CFRelease(oversized);
    for (UInt32 id = 101; id < 229; id++) {
        AudioServerPlugInClientInfo client = { .mClientID = id };
        I->RemoveDeviceClient(drv, device, &client);
    }

    CHECK(setGain(device, 0.25f) == noErr, "arms the call app's saved level");
    AudioServerPlugInClientInfo caller = { .mClientID = 30, .mProcessID = 300, .mBundleID = CFSTR("test.whoprrr.player") };
    I->AddDeviceClient(drv, device, &caller);
    SInt32 pid = caller.mProcessID;
    CFNumberRef pidNumber = CFNumberCreate(NULL, kCFNumberSInt32Type, &pid);
    const void* pidValues[] = { pidNumber };
    CFArrayRef callList = CFArrayCreate(NULL, pidValues, 1, &kCFTypeArrayCallBacks);
    CHECK(setProperty(device, 'wscb', sizeof callList, &callList) == noErr, "assigns a running client to the call return");
    Float32 voice[] = { 0.8f, -0.4f }, callReturn[2];
    I->DoIOOperation(drv, device, output, caller.mClientID, kAudioServerPlugInIOOperationProcessOutput, 1, &cycle, voice, NULL);
    I->DoIOOperation(drv, device, callInput, 1, kAudioServerPlugInIOOperationReadInput, 1, &cycle, callReturn, NULL);
    CHECK(voice[0] == 0 && voice[1] == 0, "call audio leaves the processed mix");
    CHECK(callReturn[0] == 0.2f && callReturn[1] == -0.1f, "the call return applies only the saved per-app gain");
    CFRelease(callList);
    CFRelease(pidNumber);
    callList = CFArrayCreate(NULL, NULL, 0, &kCFTypeArrayCallBacks);
    CHECK(setProperty(device, 'wscb', sizeof callList, &callList) == noErr, "clears the call route");
    I->DoIOOperation(drv, device, callInput, 1, kAudioServerPlugInIOOperationReadInput, 1, &cycle, callReturn, NULL);
    CHECK(callReturn[0] == 0 && callReturn[1] == 0, "a released call leaves no stale return");
    I->RemoveDeviceClient(drv, device, &caller);
    CFRelease(callList);

    SInt64 lockedRate = 48000;
    CFNumberRef rateNumber = CFNumberCreate(NULL, kCFNumberSInt64Type, &lockedRate);
    CHECK(setProperty(device, 'wsrt', sizeof rateNumber, &rateNumber) == noErr, "locks the Sound rate to the renderer");
    CFRelease(rateNumber);
    AudioValueRange available[4];
    UInt32 availableSize = 0;
    get(device, kAudioDevicePropertyAvailableNominalSampleRates, kAudioObjectPropertyScopeGlobal,
        0, NULL, available, sizeof available, &availableSize);
    CHECK(availableSize == sizeof(AudioValueRange) && available[0].mMinimum == 48000, "publishes only the locked nominal rate");
    Float64 otherRate = 44100;
    CHECK(setProperty(device, kAudioDevicePropertyNominalSampleRate, sizeof otherRate, &otherRate) != noErr,
          "an app cannot change the rate during a Sound session");
    lockedRate = 0;
    rateNumber = CFNumberCreate(NULL, kCFNumberSInt64Type, &lockedRate);
    CHECK(setProperty(device, 'wsrt', sizeof rateNumber, &rateNumber) == noErr, "releases the sample-rate lock");
    CFRelease(rateNumber);

    I->DoIOOperation(drv, device, output, 1, kAudioServerPlugInIOOperationWriteMix, 1, &cycle, second, NULL);
    cycle.mInputTime.mSampleTime += 16384;
    I->DoIOOperation(drv, device, input, 1, kAudioServerPlugInIOOperationReadInput, 1, &cycle, first, NULL);
    CHECK(first[0] == 0 && first[1] == 0, "input will not replay a buffer after the ring laps");
}

static const AudioObjectPropertyAddress exportAddress = { 'wsmx', kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };

static OSStatus exportRequest(AudioObjectID device, pid_t pid, CFStringRef op, CFStringRef nonce) {
    const void* keys[] = { CFSTR("op"), CFSTR("nonce") };
    const void* values[] = { op, nonce };
    CFDictionaryRef request = CFDictionaryCreate(NULL, keys, values, 2,
                                                 &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    OSStatus status = I->SetPropertyData(drv, device, pid, &exportAddress, 0, NULL, sizeof(request), &request);
    CFRelease(request);
    return status;
}

static bool exportName(AudioObjectID device, pid_t pid, char* name) {
    UInt32 size = 0;
    CFDictionaryRef reply = NULL;
    if (I->GetPropertyData(drv, device, pid, &exportAddress, 0, NULL, sizeof(reply), &size, &reply) != noErr) {
        return false;
    }
    CFStringRef value = CFDictionaryGetValue(reply, CFSTR("name"));
    bool valid = value && CFStringGetCString(value, name, WhoprrrSoundRingNameLength + 1, kCFStringEncodingASCII);
    CFRelease(reply);
    return valid;
}

static const WhoprrrSoundRingRegion* mapExport(const char* name) {
    int fd = shm_open(name, O_RDONLY, 0);
    if (fd < 0) return NULL;
    void* region = mmap(NULL, sizeof(WhoprrrSoundRingRegion), PROT_READ, MAP_SHARED, fd, 0);
    close(fd);
    return region == MAP_FAILED ? NULL : region;
}

static bool exportNameGone(const char* name) {
    int fd = shm_open(name, O_RDONLY, 0);
    if (fd < 0) return errno == ENOENT;
    close(fd);
    return false;
}

static Float32 exportSample(const _Atomic uint64_t* lane, int64_t time) {
    uint64_t bits = atomic_load(&lane[time & (WhoprrrSoundRingFrames - 1)]);
    Float32 samples[2];
    memcpy(samples, &bits, sizeof(bits));
    return samples[0];
}

static void testSoundExport(AudioObjectID device, AudioObjectID output) {
    CFStringRef nonce = CFSTR("00000000-0000-0000-0000-000000000001");
    CFStringRef next = CFSTR("00000000-0000-0000-0000-000000000002");
    pid_t pid = getpid();
    char name[WhoprrrSoundRingNameLength + 1] = "", nextName[sizeof(name)] = "";
    Boolean settable = false;
    CHECK(I->HasProperty(drv, device, pid, &exportAddress) &&
          I->IsPropertySettable(drv, device, pid, &exportAddress, &settable) == noErr && settable,
          "exports a settable wsmx property");
    CHECK(exportRequest(device, 0, CFSTR("attach"), nonce) != noErr, "host pid cannot attach");
    CHECK(exportRequest(device, getppid(), CFSTR("attach"), nonce) != noErr, "a caller without the allowed identity cannot attach");
    CHECK(exportRequest(device, pid, CFSTR("attach"), nonce) == noErr, "approved fake-host caller can attach");
    CHECK(exportRequest(device, pid, CFSTR("ack"), nonce) != noErr, "cannot acknowledge before receiving a name");
    CHECK(!exportName(device, getppid(), name) && exportName(device, pid, name), "only the attaching process receives the name");
    CHECK(!exportName(device, pid, nextName), "name is delivered only once");
    const WhoprrrSoundRingRegion* region = mapExport(name);
    CHECK(region && region->header.magic == WhoprrrSoundRingMagic &&
          region->header.regionBytes == sizeof(*region), "the named region has the expected layout");
    CHECK(exportRequest(device, pid, CFSTR("ack"), next) != noErr, "rejects acknowledgements for the wrong nonce");
    CHECK(exportRequest(device, pid, CFSTR("ack"), nonce) == noErr && exportNameGone(name), "ack unlinks the name");
    if (!region) return;

    const WhoprrrSoundRingHeader* h = &region->header;
    uint64_t epoch = atomic_load(&h->epoch);
    CHECK(I->StartIO(drv, device, 1) == noErr && atomic_load(&h->epoch) > epoch && atomic_load(&h->ioRunning),
          "first StartIO starts a fresh export epoch");
    const Float32 levels[] = { 0.25f, 0 };
    const void* gainKeys[] = { CFSTR("test.whoprrr.player"), CFSTR("@pending") };
    const void* gainValues[] = { CFNumberCreate(NULL, kCFNumberFloat32Type, &levels[0]),
                                 CFNumberCreate(NULL, kCFNumberFloat32Type, &levels[1]) };
    CFDictionaryRef gains = CFDictionaryCreate(NULL, gainKeys, gainValues, 2,
                                               &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CHECK(setProperty(device, 'wsgn', sizeof gains, &gains) == noErr, "publishes saved and pending gain before new clients render");
    CFRelease(gains);
    CFRelease(gainValues[0]);
    CFRelease(gainValues[1]);
    AudioServerPlugInClientInfo player = { .mClientID = 12, .mBundleID = CFSTR("test.whoprrr.player") };
    AudioServerPlugInClientInfo pending = { .mClientID = 13, .mProcessID = 49719 };
    I->AddDeviceClient(drv, device, &player);
    I->AddDeviceClient(drv, device, &pending);
    AudioServerPlugInIOCycleInfo cycle = {0};
    cycle.mOutputTime.mSampleTime = 16000;
    cycle.mOutputTime.mHostTime = 1234;
    cycle.mCurrentTime.mHostTime = 1200;
    Float32 mix[] = {1, -1, 1, -1};
    I->DoIOOperation(drv, device, output, player.mClientID, kAudioServerPlugInIOOperationProcessOutput, 2, &cycle, mix, NULL);
    I->DoIOOperation(drv, device, output, pending.mClientID, kAudioServerPlugInIOOperationProcessOutput, 1, &cycle, mix + 2, NULL);
    I->DoIOOperation(drv, device, output, 1, kAudioServerPlugInIOOperationWriteMix, 2, &cycle, mix, NULL);
    CHECK(exportSample(region->main, 16000) == 0.25f && exportSample(region->main, 16001) == 0 &&
          atomic_load(&h->validStart) == 16000 && atomic_load(&h->writeEnd) == 16002,
          "exports first samples of saved and pending clients at their post-gain levels");
    CHECK(atomic_load(&h->anchorHostTime) == 1234 && atomic_load(&h->anchorSampleTime) == 16000 &&
          atomic_load(&h->writerHeartbeat) == 1200 && atomic_load(&h->cycleFrames) == 2,
          "publishes the cycle clock anchor and heartbeat");

    pid_t callPID = 49720;
    CFNumberRef callNumber = CFNumberCreate(NULL, kCFNumberIntType, &callPID);
    const void* calls[] = { callNumber };
    CFArrayRef callList = CFArrayCreate(NULL, calls, 1, &kCFTypeArrayCallBacks);
    CHECK(setProperty(device, 'wscb', sizeof callList, &callList) == noErr, "publishes call lane membership");
    CFRelease(callList);
    CFRelease(callNumber);
    AudioServerPlugInClientInfo call = { .mClientID = 14, .mProcessID = callPID, .mBundleID = CFSTR("test.whoprrr.player") };
    I->AddDeviceClient(drv, device, &call);
    cycle.mOutputTime.mSampleTime = 16004;
    Float32 callSample[] = {0.5f, -0.5f};
    I->DoIOOperation(drv, device, output, call.mClientID, kAudioServerPlugInIOOperationProcessOutput, 1, &cycle, callSample, NULL);
    I->DoIOOperation(drv, device, output, 1, kAudioServerPlugInIOOperationWriteMix, 1, &cycle, callSample, NULL);
    CHECK(exportSample(region->main, 16004) == 0 && exportSample(region->call, 16004) == 0.125f &&
          atomic_load(&h->callActive), "call audio is exported separately at the same sample time");
    CHECK(exportSample(region->main, 16002) == 0 && exportSample(region->call, 16003) == 0 &&
          atomic_load(&h->gapFrames) == 2, "short holes in both lanes are zero-filled");

    epoch = atomic_load(&h->epoch);
    cycle.mOutputTime.mSampleTime = 20000;
    I->DoIOOperation(drv, device, output, 1, kAudioServerPlugInIOOperationWriteMix, 2, &cycle, mix, NULL);
    CHECK(atomic_load(&h->epoch) > epoch && atomic_load(&h->validStart) == 20000 && atomic_load(&h->writeEnd) == 20002,
          "a sample-time jump invalidates older audio");
    epoch = atomic_load(&h->epoch);
    uint64_t oldRate = atomic_load(&h->sampleRate);
    deferChanges = true;
    CHECK(mirrorVolume(device, 0.5f, 0, 1, 1) == noErr && pendingChangeCount == 1 && atomic_load(&h->ioRunning),
          "a control change can be requested during IO");
    CHECK(I->StopIO(drv, device, 1) == noErr && finishChange(0, false) == noErr &&
          !atomic_load(&h->ioRunning) && !atomic_load(&h->revoked) && atomic_load(&h->epoch) == epoch &&
          atomic_load(&h->sampleRate) == oldRate && atomic_load(&h->writeEnd) == 20002,
          "control perform leaves the stopped IO and shared-ring mapping intact");
    deferChanges = false;
    CHECK(I->StartIO(drv, device, 1) == noErr && atomic_load(&h->ioRunning) && atomic_load(&h->epoch) > epoch,
          "normal IO restart reprimes the same export mapping");
    cycle.mOutputTime.mSampleTime = 22000;
    Float32 resumedMix[] = { 0.5f, -0.5f };
    Float32 resumedCall[] = { 0.5f, -0.5f };
    I->DoIOOperation(drv, device, output, player.mClientID, kAudioServerPlugInIOOperationProcessOutput, 1, &cycle, resumedMix, NULL);
    I->DoIOOperation(drv, device, output, call.mClientID, kAudioServerPlugInIOOperationProcessOutput, 1, &cycle, resumedCall, NULL);
    I->DoIOOperation(drv, device, output, 1, kAudioServerPlugInIOOperationWriteMix, 1, &cycle, resumedMix, NULL);
    CHECK(exportSample(region->main, 22000) == 0.125f && exportSample(region->call, 22000) == 0.125f &&
          atomic_load(&h->callActive), "clients, per-app gains and call membership survive a control change");
    epoch = atomic_load(&h->epoch);
    CHECK(I->StopIO(drv, device, 1) == noErr && !atomic_load(&h->ioRunning), "last StopIO marks the writer idle");
    CHECK(I->PerformDeviceConfigurationChange(drv, device, 44100, NULL) == noErr && atomic_load(&h->epoch) > epoch &&
          atomic_load(&h->sampleRate) == 44100 && atomic_load(&h->writeEnd) == 0, "rate change clears exported bounds");

    CHECK(exportRequest(device, pid, CFSTR("attach"), next) == noErr && atomic_load(&h->revoked) &&
          exportName(device, pid, nextName) && exportNameGone(name), "a new attach revokes the old mapping");
    const WhoprrrSoundRingRegion* expired = mapExport(nextName);
    for (unsigned i = 0; expired && i < 60 && !atomic_load(&expired->header.revoked); i++) usleep(50000);
    CHECK(expired && exportNameGone(nextName) && atomic_load(&expired->header.revoked), "ack timeout unlinks and revokes the pending region");
    CHECK(exportRequest(device, pid, CFSTR("ack"), next) != noErr, "expired attachment cannot be acknowledged");
    if (expired) munmap((void*)expired, sizeof(*expired));
    munmap((void*)region, sizeof(*region));

    I->RemoveDeviceClient(drv, device, &player);
    I->RemoveDeviceClient(drv, device, &pending);
    I->RemoveDeviceClient(drv, device, &call);
    CFArrayRef empty = CFArrayCreate(NULL, NULL, 0, &kCFTypeArrayCallBacks);
    setProperty(device, 'wscb', sizeof empty, &empty);
    CFRelease(empty);
}

static void benchmarkLoopback(AudioObjectID device, AudioObjectID input, AudioObjectID output, Boolean sound, Boolean export) {
    enum { frames = 256, rounds = 200000 };
    Float32 playback[frames * 2], capture[frames * 2];
    for (size_t i = 0; i < frames * 2; i++) playback[i] = 0.25f;
    AudioServerPlugInClientInfo app = { .mClientID = 12, .mBundleID = CFSTR("test.whoprrr.player") };
    I->AddDeviceClient(drv, device, &app);
    if (sound) setGain(device, 0.5f);
    AudioServerPlugInIOCycleInfo cycle = {0};
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    const WhoprrrSoundRingRegion* region = NULL;
    CFStringRef nonce = CFSTR("00000000-0000-0000-0000-000000000003");
    if (export) {
        char name[WhoprrrSoundRingNameLength + 1];
        if (exportRequest(device, getpid(), CFSTR("attach"), nonce) == noErr && exportName(device, getpid(), name)) {
            region = mapExport(name);
        }
        CHECK(region && exportRequest(device, getpid(), CFSTR("ack"), nonce) == noErr, "benchmark attaches to the export");
        if (!region) return;
    }
    // Warm the code and data before measuring. Copy the source for both variants.
    for (int run = -1; run < 5; run++) {
        UInt64 start = mach_absolute_time();
        for (int i = 0; i < rounds; i++) {
            Float32 buffer[frames * 2];
            memcpy(buffer, playback, sizeof buffer);
            cycle.mInputTime.mSampleTime = cycle.mOutputTime.mSampleTime = i * frames;
            if (sound) I->DoIOOperation(drv, device, output, app.mClientID, kAudioServerPlugInIOOperationProcessOutput,
                                        frames, &cycle, buffer, NULL);
            I->DoIOOperation(drv, device, output, 1, kAudioServerPlugInIOOperationWriteMix, frames, &cycle, buffer, NULL);
            if (!export)
                I->DoIOOperation(drv, device, input, 1, kAudioServerPlugInIOOperationReadInput, frames, &cycle, capture, NULL);
        }
        double micros = (double)(mach_absolute_time() - start) * timebase.numer / timebase.denom / 1000.0 / rounds;
        if (run >= 0) printf("%s bench run %d: %.3f µs per 256 stereo frames\n", export ? "export" : "loopback", run + 1, micros);
    }
    if (region) {
        capture[0] = exportSample(region->main, (rounds - 1) * frames);
        munmap((void*)region, sizeof(*region));
        exportRequest(device, getpid(), CFSTR("detach"), nonce);
    }
    CHECK(capture[0] == (sound ? 0.125f : 0.25f), "benchmark captured the expected signal");
    I->RemoveDeviceClient(drv, device, &app);
}

int main(int argc, char** argv) {
    if (argc < 2) { printf("usage: driver_test <path to .driver> [--sound] [--export] [--bench]\n"); return 2; }
    Boolean sound = false, export = false, bench = false;
    for (int i = 2; i < argc; i++) {
        if (strcmp(argv[i], "--sound") == 0) sound = true;
        if (strcmp(argv[i], "--bench") == 0) bench = true;
        if (strcmp(argv[i], "--export") == 0) export = sound = true;
    }
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8*)argv[1], strlen(argv[1]), true);
    CFPlugInRef plugin = CFPlugInCreate(NULL, url);
    CHECK(plugin != NULL, "bundle loads as a CFPlugIn");
    if (!plugin) return 1;
    CFArrayRef fac = CFPlugInFindFactoriesForPlugInTypeInPlugIn(kAudioServerPlugInTypeUUID, plugin);
    CHECK(fac && CFArrayGetCount(fac) == 1, "declares one AudioServerPlugIn factory");
    drv = (AudioServerPlugInDriverRef)CFPlugInInstanceCreate(NULL, CFArrayGetValueAtIndex(fac, 0), kAudioServerPlugInTypeUUID);
    CHECK(drv != NULL, "factory returns the driver");
    I = *drv;
    hostRef = &hostIface;
    CHECK(I->Initialize(drv, hostRef) == 0, "Initialize");

    AudioObjectID ids[4]; UInt32 n = 0; OSStatus st;
    st = get(kAudioObjectPlugInObject, kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal, 0, NULL, ids, sizeof ids, &n);
    CHECK(st == 0 && n == sizeof(AudioObjectID), "plug-in lists exactly one device");
    AudioObjectID dev = ids[0];

    const char* expectedUID = sound ? "gg.tico.whopper.sound" : "WhopperMicDevice_UID";
    CFStringRef uid = sound ? CFSTR("gg.tico.whopper.sound") : CFSTR("WhopperMicDevice_UID");
    AudioObjectID found = 0;
    st = get(kAudioObjectPlugInObject, kAudioPlugInPropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal, sizeof(uid), &uid, &found, sizeof found, NULL);
    CHECK(st == 0 && found == dev, "UID translates to the device");

    CFStringRef s = NULL;
    st = get(dev, kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, 0, NULL, &s, sizeof s, NULL);
    CHECK(st == 0 && s && cfEq(s, sound ? "Whoprrr Sound" : "Whoprrr Mic"), "device has its expected display name");
    st = get(dev, kAudioDevicePropertyDeviceUID, kAudioObjectPropertyScopeGlobal, 0, NULL, &s, sizeof s, NULL);
    CHECK(st == 0 && s && cfEq(s, expectedUID), "device UID is stable");
    UInt32 v = 0;
    get(dev, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal, 0, NULL, &v, sizeof v, NULL);
    CHECK(v == kAudioDeviceTransportTypeVirtual, "transport type is virtual");

    get(dev, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeInput, 0, NULL, &v, sizeof v, NULL);
    CHECK(v == (sound ? 0 : 1), "default input eligibility");
    get(dev, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeOutput, 0, NULL, &v, sizeof v, NULL);
    CHECK(v == (sound ? 1 : 0), "default output eligibility");

    AudioObjectID in[2] = {0}, out[2] = {0};
    get(dev, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput, 0, NULL, in, sizeof in, &n);
    CHECK(n == (sound ? 2 : 1) * sizeof(AudioObjectID), "Sound adds a separate call return input");
    get(dev, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, 0, NULL, out, sizeof out, &n);
    CHECK(n == sizeof(AudioObjectID), "one output stream");

    AudioStreamBasicDescription f;
    st = get(in[0], kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal, 0, NULL, &f, sizeof f, NULL);
    CHECK(st == 0 && f.mChannelsPerFrame == 2 && f.mSampleRate == 48000.0 && (f.mFormatFlags & kAudioFormatFlagIsFloat), "input format: 48 kHz stereo float");
    UInt32 dir = 9;
    get(in[0], kAudioStreamPropertyDirection, kAudioObjectPropertyScopeGlobal, 0, NULL, &dir, sizeof dir, NULL);
    CHECK(dir == 1, "input stream direction is input");

    AudioValueRange rates[8];
    get(dev, kAudioDevicePropertyAvailableNominalSampleRates, kAudioObjectPropertyScopeGlobal, 0, NULL, rates, sizeof rates, &n);
    CHECK(n / sizeof(AudioValueRange) == 4 && rates[1].mMinimum == 48000.0, "offers 44.1/48/88.2/96 kHz");

    if (!sound) {
        AudioObjectID source = kAudioObjectUnknown;
        const AudioObjectPropertyScope inputScope = kAudioObjectPropertyScopeInput;
        st = get(dev, kAudioObjectPropertyControlList, inputScope, 0, NULL, &source, sizeof source, &n);
        CHECK(st == noErr && n == sizeof source && source != kAudioObjectUnknown, "mic publishes one input control");
        st = get(dev, kAudioObjectPropertyControlList, kAudioObjectPropertyScopeOutput, 0, NULL, &v, sizeof v, &n);
        CHECK(st == noErr && n == 0, "mic input control is absent from output scope");
        AudioClassID cls = 0;
        st = get(source, kAudioObjectPropertyClass, kAudioObjectPropertyScopeGlobal, 0, NULL, &cls, sizeof cls, NULL);
        CHECK(st == noErr && cls == kAudioDataSourceControlClassID, "control is a HAL data source");
        UInt32 current = 0, available = 0;
        st = get(source, kAudioSelectorControlPropertyCurrentItem, kAudioObjectPropertyScopeGlobal,
                 0, NULL, &current, sizeof current, NULL);
        CHECK(st == noErr && current != 0, "mic reports its current source");
        st = get(source, kAudioSelectorControlPropertyAvailableItems, kAudioObjectPropertyScopeGlobal,
                 0, NULL, &available, sizeof available, &n);
        CHECK(st == noErr && n == sizeof available && available == current, "mic reports one available source");
        CFStringRef name = NULL;
        st = get(source, kAudioSelectorControlPropertyItemName, kAudioObjectPropertyScopeGlobal,
                 sizeof current, &current, &name, sizeof name, NULL);
        CHECK(st == noErr && name && cfEq(name, "Whoprrr Mic"), "HAL can translate the input data source name");
        if (name) CFRelease(name);
    }

    // Unknown property is refused, not crashed on.
    st = get(dev, 'nope', kAudioObjectPropertyScopeGlobal, 0, NULL, &v, sizeof v, NULL);
    CHECK(st == kAudioHardwareUnknownPropertyError, "unknown property is an error");

    // Loopback through the ring.
    CHECK(I->StartIO(drv, dev, 1) == 0, "StartIO");
    Float64 t0 = 0; UInt64 h0 = 0, seed = 0, h1 = 0, seed1 = 0; Float64 t1 = 0;
    I->GetZeroTimeStamp(drv, dev, 1, &t0, &h0, &seed);
    usleep(500000);
    I->GetZeroTimeStamp(drv, dev, 1, &t1, &h1, &seed1);
    CHECK(t1 >= t0 && h1 >= h0 && seed == seed1, "zero timestamps advance monotonically");

    Boolean will = false, inplace = false;
    I->WillDoIOOperation(drv, dev, 1, kAudioServerPlugInIOOperationWriteMix, &will, &inplace);
    CHECK(will, "does WriteMix");
    I->WillDoIOOperation(drv, dev, 1, kAudioServerPlugInIOOperationReadInput, &will, &inplace);
    CHECK(will, "does ReadInput");
    I->WillDoIOOperation(drv, dev, 1, kAudioServerPlugInIOOperationProcessOutput, &will, &inplace);
    CHECK(will == sound, "only the Sound variant processes per-client output");

    enum { N = 512 };
    Float32 outBuf[N * 2], inBuf[N * 2];
    for (int i = 0; i < N; i++) { outBuf[i * 2] = sinf(0.05f * i); outBuf[i * 2 + 1] = -sinf(0.05f * i); }
    AudioServerPlugInIOCycleInfo info; memset(&info, 0, sizeof info);
    info.mOutputTime.mSampleTime = 100000; info.mInputTime.mSampleTime = 100000;      // same timeline position
    I->DoIOOperation(drv, dev, out[0], 1, kAudioServerPlugInIOOperationWriteMix, N, &info, outBuf, NULL);
    I->DoIOOperation(drv, dev, in[0], 1, kAudioServerPlugInIOOperationReadInput, N, &info, inBuf, NULL);
    CHECK(memcmp(outBuf, inBuf, sizeof outBuf) == 0, "samples written to the output come out of the input, bit-exact");

    I->DoIOOperation(drv, dev, in[0], 1, kAudioServerPlugInIOOperationReadInput, N, &info, inBuf, NULL);
    int allZero = 1; for (int i = 0; i < N * 2; i++) if (inBuf[i] != 0) allZero = 0;
    CHECK(allZero, "audio is consumed once: a stalled writer gives silence, not a replay");

    info.mOutputTime.mSampleTime = 16384 - 100; info.mInputTime.mSampleTime = 16384 - 100;     // straddles the ring wrap
    I->DoIOOperation(drv, dev, out[0], 1, kAudioServerPlugInIOOperationWriteMix, N, &info, outBuf, NULL);
    I->DoIOOperation(drv, dev, in[0], 1, kAudioServerPlugInIOOperationReadInput, N, &info, inBuf, NULL);
    CHECK(memcmp(outBuf, inBuf, sizeof outBuf) == 0, "loopback survives the ring wrap-around");

    if (sound) {
        testSound(dev, in[0], in[1], out[0]);
        testSoundReadbackCounters(dev, in[0], out[0]);
    }
    if (bench && !export) benchmarkLoopback(dev, in[0], out[0], sound, false);

    // Sample rate change.
    int configurations = changeRequests;
    Float64 want = 96000.0;
    AudioObjectPropertyAddress ra = { kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    st = I->SetPropertyData(drv, dev, 0, &ra, 0, NULL, sizeof want, &want);
    Float64 now = 0; get(dev, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, 0, NULL, &now, sizeof now, NULL);
    CHECK(st == 0 && changeRequests == configurations + 1 && now == 96000.0, "sample rate change goes through the host and applies");
    want = 12345.0;
    st = I->SetPropertyData(drv, dev, 0, &ra, 0, NULL, sizeof want, &want);
    CHECK(st != 0, "unsupported rate is rejected");

    CHECK(I->StopIO(drv, dev, 1) == 0, "StopIO");
    if (export) testSoundExport(dev, out[0]);
    if (bench && export) benchmarkLoopback(dev, in[0], out[0], sound, true);
    printf(failures ? "\nFAILED (%d)\n" : "\nALL PASS\n", failures);
    return failures ? 1 : 0;
}
