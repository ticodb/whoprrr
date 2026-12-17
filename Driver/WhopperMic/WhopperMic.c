// Whoprrr Mic: a virtual microphone for macOS (AudioServerPlugIn).
//
// A loopback device with one output stream and one input stream. The Whoprrr app writes processed microphone
// audio to the output stream; every app that records from "Whoprrr Mic" reads it from the input stream. All the
// audio work happens in the app; this driver only moves samples through a ring buffer and keeps time.
//
// Written from the AudioServerPlugIn contract (CoreAudio/AudioServerPlugIn.h). MIT-style: no third-party code.

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <string.h>
#include <stdlib.h>
#include <math.h>

#ifdef WHOPRRR_SOUND
#include <stdatomic.h>
#include <os/log.h>
#define kWhopperDeviceUID   "gg.tico.whopper.sound"
#define kWhopperModelUID    "gg.tico.whopper.sound.model"
#define kWhopperDeviceName  "Whoprrr Sound"
#define kWhopperInputName   "Whoprrr Sound Return"
#define kWhopperOutputName  "Whoprrr Sound Output"
#define kWhopperFactory     WhopperSound_Create
#else
#define kWhopperDeviceUID   "WhopperMicDevice_UID"
#define kWhopperModelUID    "WhopperMicModel_UID"
#define kWhopperDeviceName  "Whoprrr Mic"
#define kWhopperInputName   "Whoprrr Mic Input"
#define kWhopperOutputName  "Whopper Mic Output"
#define kWhopperFactory     WhopperMic_Create
#endif
#define kWhopperManufacturer "Whoprrr"

enum {
    kObjectID_PlugIn       = kAudioObjectPlugInObject,
    kObjectID_Device       = 2,
    kObjectID_Stream_Input = 3,
    kObjectID_Stream_Output = 4,
#ifdef WHOPRRR_SOUND
    kObjectID_Stream_Call = 7,
#endif
#ifndef WHOPRRR_SOUND
    kObjectID_InputSource = 5,
    kProcessedMicSource = 1,
#endif
};

#define kChannels      2
#define kRingFrames    16384            // power of two
#define kZeroTSPeriod  kRingFrames
static const Float64 kSampleRates[] = { 44100.0, 48000.0, 88200.0, 96000.0 };
#define kNumRates (sizeof(kSampleRates) / sizeof(kSampleRates[0]))

static pthread_mutex_t gMutex = PTHREAD_MUTEX_INITIALIZER;
static UInt32 gRefCount = 0;
static AudioServerPlugInHostRef gHost = NULL;
static Float64 gSampleRate = 48000.0;

static OSStatus RequestDeviceChange(UInt64 action) {
    return gHost ? gHost->RequestDeviceConfigurationChange(gHost, kObjectID_Device, action, NULL) : noErr;
}

#ifdef WHOPRRR_SOUND
// HAL lifecycle callbacks can wait for each other during start/stop. Keep that
// lock independent of gain publication, client registration and diagnostics.
static pthread_mutex_t gSoundIOMutex = PTHREAD_MUTEX_INITIALIZER;
static _Atomic UInt64 gIOClients;
static _Atomic UInt64 gReadUnderflowFrames;
static _Atomic UInt64 gReadOverflowFrames;
static _Atomic UInt64 gIOLifecycleContentions;
_Static_assert(__atomic_always_lock_free(sizeof(UInt64), 0), "Sound IO counters must be lock-free");

static _Atomic UInt64 gAnchorHostTime;
static _Atomic Float64 gTicksPerFrame;
static _Atomic UInt64 gTimestampSeed = 1;
#else
static UInt64 gIOClients;
static UInt64 gAnchorHostTime;
static Float64 gTicksPerFrame;
static UInt64 gTimestampSeed = 1;
static Float32 gRing[kRingFrames * kChannels];
#endif

#ifdef WHOPRRR_SOUND
#include "SoundVolume.h"
enum { kSoundTiming = 'wstm', kSoundCallList = 'wscb', kSoundRate = 'wsrt', kSoundDiagnostics = 'wsdg', kSoundClientCount = 128 };
static _Atomic UInt32 gSoundRateLock;
#include "SoundCalls.h"
#include "SoundExport.h"
#include "SoundGains.h"

static const AudioServerPlugInCustomPropertyInfo kSoundCustomInfo[] = {
    { kSoundGainTable, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, kAudioServerPlugInCustomPropertyDataTypeNone },
    { kSoundVolumeState, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, kAudioServerPlugInCustomPropertyDataTypeNone },
    { kSoundTiming, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, kAudioServerPlugInCustomPropertyDataTypeNone },
    { kSoundCallList, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, kAudioServerPlugInCustomPropertyDataTypeNone },
    { kSoundRate, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, kAudioServerPlugInCustomPropertyDataTypeNone },
    { kSoundDiagnostics, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, kAudioServerPlugInCustomPropertyDataTypeNone },
    { kSoundMixExport, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, kAudioServerPlugInCustomPropertyDataTypeNone },
};
static _Atomic UInt64 gSampleTags[kRingFrames];
static _Atomic UInt64 gSoundSamples[kRingFrames];
static _Atomic SInt64 gWriteEnd;

static void ResetSoundReadback(void) {
    for (size_t i = 0; i < kRingFrames; i++) {
        atomic_store_explicit(&gSampleTags[i], 0, memory_order_relaxed);
    }
    atomic_store_explicit(&gWriteEnd, 0, memory_order_relaxed);
}

static void WriteSoundReadback(const Float32* buffer, UInt32 frames, SInt64 time) {
    for (UInt32 i = 0; i < frames; i++) {
        SInt64 frame = time + i;
        if (frame < 0) continue;
        size_t slot = (size_t)frame & (kRingFrames - 1);
        UInt64 stereo;
        memcpy(&stereo, buffer + i * kChannels, sizeof(stereo));
        // Invalidate the old timestamp before publishing the new sample. A reader
        // can consume its timestamp only if the writer has not reused that slot.
        atomic_store(&gSampleTags[slot], 0);
        atomic_store(&gSoundSamples[slot], stereo);
        atomic_store(&gSampleTags[slot], (UInt64)frame + 1);
    }
    atomic_store_explicit(&gWriteEnd, time + frames, memory_order_relaxed);
}

static void ReadSoundReadback(Float32* buffer, UInt32 frames, SInt64 time) {
    UInt64 underflow = 0, overflow = 0;
    SInt64 writeEnd = atomic_load_explicit(&gWriteEnd, memory_order_relaxed);
    for (UInt32 i = 0; i < frames; i++) {
        SInt64 frame = time + i;
        size_t slot = (size_t)frame & (kRingFrames - 1);
        UInt64 expected = (UInt64)frame + 1;
        UInt64 tag = atomic_load(&gSampleTags[slot]);
        if (frame >= 0 && tag == expected) {
            UInt64 stereo = atomic_load(&gSoundSamples[slot]);
            if (atomic_compare_exchange_strong(&gSampleTags[slot], &tag, 0)) {
                memcpy(buffer + i * kChannels, &stereo, sizeof(stereo));
                continue;
            }
        }
        buffer[i * kChannels] = 0;
        buffer[i * kChannels + 1] = 0;
        if (frame >= 0 && (tag > expected || writeEnd - frame > kRingFrames)) overflow++;
        else underflow++;
    }
    if (underflow) atomic_fetch_add_explicit(&gReadUnderflowFrames, underflow, memory_order_relaxed);
    if (overflow) atomic_fetch_add_explicit(&gReadOverflowFrames, overflow, memory_order_relaxed);
}

static void LockSoundIOLifecycle(void) {
    if (pthread_mutex_trylock(&gSoundIOMutex) == 0) return;
    atomic_fetch_add_explicit(&gIOLifecycleContentions, 1, memory_order_relaxed);
    pthread_mutex_lock(&gSoundIOMutex);
}

static _Atomic UInt64 gOutputTiming;

static OSStatus SetSoundTiming(CFPropertyListRef value) {
    if (!value || CFGetTypeID(value) != CFArrayGetTypeID() || CFArrayGetCount(value) != 2) {
        return kAudioHardwareIllegalOperationError;
    }
    UInt32 frames[2];
    for (CFIndex i = 0; i < 2; i++) {
        CFNumberRef number = CFArrayGetValueAtIndex(value, i);
        SInt64 count;
        if (CFGetTypeID(number) != CFNumberGetTypeID() ||
            !CFNumberGetValue(number, kCFNumberSInt64Type, &count) || count < 0 || count > UINT32_MAX) {
            return kAudioHardwareIllegalOperationError;
        }
        frames[i] = (UInt32)count;
    }
    UInt64 timing = ((UInt64)frames[0] << 32) | frames[1];
    if (atomic_exchange_explicit(&gOutputTiming, timing, memory_order_relaxed) != timing && gHost) {
        const AudioObjectPropertyAddress changes[] = {
            { kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain },
            { kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain },
        };
        gHost->PropertiesChanged(gHost, kObjectID_Device, 2, changes);
    }
    return noErr;
}
#endif

static void UpdateTicksPerFrame(void) {
    mach_timebase_info_data_t tb; mach_timebase_info(&tb);
    Float64 ticksPerSecond = 1.0e9 * (Float64)tb.denom / (Float64)tb.numer;
#ifdef WHOPRRR_SOUND
    atomic_store_explicit(&gTicksPerFrame, ticksPerSecond / gSampleRate, memory_order_relaxed);
    atomic_store_explicit(&gGainRampFrames, (UInt32)(gSampleRate * 0.010), memory_order_relaxed);
#else
    gTicksPerFrame = ticksPerSecond / gSampleRate;
#endif
}

static AudioStreamBasicDescription CurrentFormat(void) {
    AudioStreamBasicDescription f = {0};
    f.mSampleRate = gSampleRate; f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    f.mBytesPerPacket = kChannels * 4; f.mFramesPerPacket = 1; f.mBytesPerFrame = kChannels * 4;
    f.mChannelsPerFrame = kChannels; f.mBitsPerChannel = 32;
    return f;
}

// MARK: - Interface forward declarations

static HRESULT   Q_QueryInterface(void*, REFIID, LPVOID*);
static ULONG     Q_AddRef(void*);
static ULONG     Q_Release(void*);
static OSStatus  Q_Initialize(AudioServerPlugInDriverRef, AudioServerPlugInHostRef);
static OSStatus  Q_CreateDevice(AudioServerPlugInDriverRef, CFDictionaryRef, const AudioServerPlugInClientInfo*, AudioObjectID*);
static OSStatus  Q_DestroyDevice(AudioServerPlugInDriverRef, AudioObjectID);
static OSStatus  Q_AddDeviceClient(AudioServerPlugInDriverRef, AudioObjectID, const AudioServerPlugInClientInfo*);
static OSStatus  Q_RemoveDeviceClient(AudioServerPlugInDriverRef, AudioObjectID, const AudioServerPlugInClientInfo*);
static OSStatus  Q_PerformConfigChange(AudioServerPlugInDriverRef, AudioObjectID, UInt64, void*);
static OSStatus  Q_AbortConfigChange(AudioServerPlugInDriverRef, AudioObjectID, UInt64, void*);
static Boolean   Q_HasProperty(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress*);
static OSStatus  Q_IsPropertySettable(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress*, Boolean*);
static OSStatus  Q_GetPropertyDataSize(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress*, UInt32, const void*, UInt32*);
static OSStatus  Q_GetPropertyData(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress*, UInt32, const void*, UInt32, UInt32*, void*);
static OSStatus  Q_SetPropertyData(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress*, UInt32, const void*, UInt32, const void*);
static OSStatus  Q_StartIO(AudioServerPlugInDriverRef, AudioObjectID, UInt32);
static OSStatus  Q_StopIO(AudioServerPlugInDriverRef, AudioObjectID, UInt32);
static OSStatus  Q_GetZeroTimeStamp(AudioServerPlugInDriverRef, AudioObjectID, UInt32, Float64*, UInt64*, UInt64*);
static OSStatus  Q_WillDoIOOperation(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32, Boolean*, Boolean*);
static OSStatus  Q_BeginIOOperation(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32, UInt32, const AudioServerPlugInIOCycleInfo*);
static OSStatus  Q_DoIOOperation(AudioServerPlugInDriverRef, AudioObjectID, AudioObjectID, UInt32, UInt32, UInt32, const AudioServerPlugInIOCycleInfo*, void*, void*);
static OSStatus  Q_EndIOOperation(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32, UInt32, const AudioServerPlugInIOCycleInfo*);

static AudioServerPlugInDriverInterface gInterface = {
    NULL,
    Q_QueryInterface, Q_AddRef, Q_Release,
    Q_Initialize, Q_CreateDevice, Q_DestroyDevice, Q_AddDeviceClient, Q_RemoveDeviceClient,
    Q_PerformConfigChange, Q_AbortConfigChange,
    Q_HasProperty, Q_IsPropertySettable, Q_GetPropertyDataSize, Q_GetPropertyData, Q_SetPropertyData,
    Q_StartIO, Q_StopIO, Q_GetZeroTimeStamp, Q_WillDoIOOperation, Q_BeginIOOperation, Q_DoIOOperation, Q_EndIOOperation,
};
static AudioServerPlugInDriverInterface* gInterfacePtr = &gInterface;
static AudioServerPlugInDriverRef gDriverRef = &gInterfacePtr;

// MARK: - Factory

void* kWhopperFactory(CFAllocatorRef allocator, CFUUIDRef requestedTypeUUID) {
    (void)allocator;
    if (!CFEqual(requestedTypeUUID, kAudioServerPlugInTypeUUID)) return NULL;
    return gDriverRef;
}

// MARK: - IUnknown

static HRESULT Q_QueryInterface(void* d, REFIID uuid, LPVOID* out) {
    if (d != gDriverRef || out == NULL) return kAudioHardwareBadObjectError;
    CFUUIDRef req = CFUUIDCreateFromUUIDBytes(NULL, uuid);
    HRESULT result = E_NOINTERFACE;
    if (CFEqual(req, IUnknownUUID) || CFEqual(req, kAudioServerPlugInDriverInterfaceUUID)) {
        pthread_mutex_lock(&gMutex); gRefCount++; pthread_mutex_unlock(&gMutex);
        *out = gDriverRef; result = S_OK;
    } else { *out = NULL; }
    CFRelease(req);
    return result;
}
static ULONG Q_AddRef(void* d) { if (d != gDriverRef) return 0; pthread_mutex_lock(&gMutex); ULONG r = ++gRefCount; pthread_mutex_unlock(&gMutex); return r; }
static ULONG Q_Release(void* d) { if (d != gDriverRef) return 0; pthread_mutex_lock(&gMutex); if (gRefCount > 0) gRefCount--; ULONG r = gRefCount; pthread_mutex_unlock(&gMutex); return r; }

// MARK: - Lifecycle

static OSStatus Q_Initialize(AudioServerPlugInDriverRef d, AudioServerPlugInHostRef host) {
    if (d != gDriverRef) return kAudioHardwareBadObjectError;
    gHost = host; UpdateTicksPerFrame();
#ifdef WHOPRRR_SOUND
    gSoundLog = os_log_create("gg.tico.whoprrr", "audio");
#endif
    return kAudioHardwareNoError;
}
static OSStatus Q_CreateDevice(AudioServerPlugInDriverRef d, CFDictionaryRef desc, const AudioServerPlugInClientInfo* c, AudioObjectID* o) {
    (void)d; (void)desc; (void)c; (void)o; return kAudioHardwareUnsupportedOperationError;
}
static OSStatus Q_DestroyDevice(AudioServerPlugInDriverRef d, AudioObjectID o) { (void)d; (void)o; return kAudioHardwareUnsupportedOperationError; }
static OSStatus Q_AddDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID o, const AudioServerPlugInClientInfo* c) {
    (void)d; (void)o; (void)c;
#ifdef WHOPRRR_SOUND
    if (!c || !c->mClientID) return kAudioHardwareIllegalOperationError;
    AddSoundClient(c);
#endif
    return kAudioHardwareNoError;
}
static OSStatus Q_RemoveDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID o, const AudioServerPlugInClientInfo* c) {
    (void)d; (void)o; (void)c;
#ifdef WHOPRRR_SOUND
    if (!c || !c->mClientID) return kAudioHardwareIllegalOperationError;
    RemoveSoundClient(c->mClientID);
#endif
    return kAudioHardwareNoError;
}

static OSStatus Q_PerformConfigChange(AudioServerPlugInDriverRef d, AudioObjectID o, UInt64 action, void* info) {
    (void)d; (void)info;
    if (o != kObjectID_Device) return kAudioHardwareBadObjectError;
#ifdef WHOPRRR_SOUND
    if (IsSoundVolumeConfigChange(action)) return PerformSoundVolumeConfigChange(action);
#endif
    pthread_mutex_lock(&gMutex);
#ifdef WHOPRRR_SOUND
    UInt32 locked = atomic_load_explicit(&gSoundRateLock, memory_order_relaxed);
    if (locked && action != locked) {
        pthread_mutex_unlock(&gMutex);
        return kAudioDeviceUnsupportedFormatError;
    }
    pthread_mutex_lock(&gSoundIOMutex);
#endif
    gSampleRate = (Float64)action;            // the requested rate travels in action
    UpdateTicksPerFrame();
#ifdef WHOPRRR_SOUND
    ResetSoundReadback();
    ResetSoundCalls();
    ResetSoundExport(action, atomic_load(&gIOClients) != 0);
    atomic_store_explicit(&gAnchorHostTime, mach_absolute_time(), memory_order_relaxed);
    atomic_fetch_add_explicit(&gTimestampSeed, 1, memory_order_release);
    pthread_mutex_unlock(&gSoundIOMutex);
#else
    memset(gRing, 0, sizeof(gRing));
#endif
    pthread_mutex_unlock(&gMutex);
    return kAudioHardwareNoError;
}
static OSStatus Q_AbortConfigChange(AudioServerPlugInDriverRef d, AudioObjectID o, UInt64 action, void* info) {
    (void)d; (void)o; (void)action; (void)info;
#ifdef WHOPRRR_SOUND
    if (o == kObjectID_Device && IsSoundVolumeConfigChange(action)) AbortSoundVolumeConfigChange(action);
#endif
    return noErr;
}

// MARK: - Property helpers

#define IS(sel, scope_) (a->mSelector == (sel))
static Boolean RateIsSupported(Float64 r) { for (size_t i = 0; i < kNumRates; i++) if (kSampleRates[i] == r) return true; return false; }

static Boolean IsStream(AudioObjectID object) {
#ifdef WHOPRRR_SOUND
    if (object == kObjectID_Stream_Call) return true;
#endif
    return object == kObjectID_Stream_Input || object == kObjectID_Stream_Output;
}

// Common to every object.
static Boolean HasCommon(const AudioObjectPropertyAddress* a) {
    switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass: case kAudioObjectPropertyClass: case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyOwnedObjects: return true;
        default: return false;
    }
}

static Boolean HasProp(AudioObjectID obj, const AudioObjectPropertyAddress* a) {
    switch (obj) {
    case kObjectID_PlugIn:
        if (HasCommon(a)) return true;
        switch (a->mSelector) {
            case kAudioObjectPropertyManufacturer: case kAudioPlugInPropertyDeviceList: case kAudioPlugInPropertyTranslateUIDToDevice:
            case kAudioPlugInPropertyResourceBundle: return true;
        }
        return false;
    case kObjectID_Device:
        if (HasCommon(a)) return true;
        switch (a->mSelector) {
#ifdef WHOPRRR_SOUND
            case kSoundMixExport:
                return a->mScope == kAudioObjectPropertyScopeGlobal && a->mElement == kAudioObjectPropertyElementMain;
            case kAudioObjectPropertyCustomPropertyInfoList: case kSoundGainTable: case kSoundVolumeState: case kSoundTiming: case kSoundCallList: case kSoundRate: case kSoundDiagnostics: return true;
#endif
            case kAudioObjectPropertyName: case kAudioObjectPropertyManufacturer:
            case kAudioDevicePropertyDeviceUID: case kAudioDevicePropertyModelUID: case kAudioDevicePropertyTransportType:
            case kAudioDevicePropertyRelatedDevices: case kAudioDevicePropertyClockDomain: case kAudioDevicePropertyDeviceIsAlive:
            case kAudioDevicePropertyDeviceIsRunning: case kAudioDevicePropertyDeviceCanBeDefaultDevice:
            case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: case kAudioDevicePropertyLatency: case kAudioDevicePropertyStreams:
            case kAudioObjectPropertyControlList: case kAudioDevicePropertySafetyOffset: case kAudioDevicePropertyNominalSampleRate:
            case kAudioDevicePropertyAvailableNominalSampleRates: case kAudioDevicePropertyIsHidden:
            case kAudioDevicePropertyPreferredChannelsForStereo: case kAudioDevicePropertyZeroTimeStampPeriod: return true;
        }
        return false;
#ifdef WHOPRRR_SOUND
    case kObjectID_Volume:
        if (ReadSoundVolumeControls().volume < 0) return false;
        if (HasCommon(a)) return true;
        switch (a->mSelector) {
            case kAudioControlPropertyScope: case kAudioControlPropertyElement:
            case kAudioLevelControlPropertyScalarValue: case kAudioLevelControlPropertyDecibelValue:
            case kAudioLevelControlPropertyDecibelRange: case kAudioLevelControlPropertyConvertScalarToDecibels:
            case kAudioLevelControlPropertyConvertDecibelsToScalar: return true;
        }
        return false;
    case kObjectID_Mute:
        return ReadSoundVolumeControls().mute >= 0 && (HasCommon(a) || a->mSelector == kAudioControlPropertyScope ||
            a->mSelector == kAudioControlPropertyElement || a->mSelector == kAudioBooleanControlPropertyValue);
#endif
#ifndef WHOPRRR_SOUND
    case kObjectID_InputSource:
        if (HasCommon(a)) return true;
        switch (a->mSelector) {
            case kAudioControlPropertyScope: case kAudioControlPropertyElement:
            case kAudioSelectorControlPropertyCurrentItem: case kAudioSelectorControlPropertyAvailableItems:
            case kAudioSelectorControlPropertyItemName: return true;
        }
        return false;
#endif
#ifdef WHOPRRR_SOUND
    case kObjectID_Stream_Call:
#endif
    case kObjectID_Stream_Input: case kObjectID_Stream_Output:
        if (HasCommon(a)) return true;
        switch (a->mSelector) {
            case kAudioStreamPropertyIsActive: case kAudioStreamPropertyDirection: case kAudioStreamPropertyTerminalType:
            case kAudioStreamPropertyStartingChannel: case kAudioStreamPropertyLatency: case kAudioStreamPropertyVirtualFormat:
            case kAudioStreamPropertyPhysicalFormat: case kAudioStreamPropertyAvailableVirtualFormats:
            case kAudioStreamPropertyAvailablePhysicalFormats: return true;
        }
        return false;
    }
    return false;
}

static Boolean Q_HasProperty(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t pid, const AudioObjectPropertyAddress* a) {
    (void)pid; return d == gDriverRef && a != NULL && HasProp(o, a);
}

static OSStatus Q_IsPropertySettable(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t pid, const AudioObjectPropertyAddress* a, Boolean* out) {
    (void)pid;
    if (d != gDriverRef || a == NULL || out == NULL) return kAudioHardwareBadObjectError;
    if (!HasProp(o, a)) return kAudioHardwareUnknownPropertyError;
    *out = false;
#ifdef WHOPRRR_SOUND
    if ((o == kObjectID_Device && (a->mSelector == kSoundGainTable || a->mSelector == kSoundVolumeState || a->mSelector == kSoundTiming ||
                                   a->mSelector == kSoundCallList || a->mSelector == kSoundRate || a->mSelector == kSoundMixExport)) ||
        (o == kObjectID_Volume && (a->mSelector == kAudioLevelControlPropertyScalarValue || a->mSelector == kAudioLevelControlPropertyDecibelValue)) ||
        (o == kObjectID_Mute && a->mSelector == kAudioBooleanControlPropertyValue)) *out = true;
#endif
    if (o == kObjectID_Device && a->mSelector == kAudioDevicePropertyNominalSampleRate) *out = true;
    if (IsStream(o) &&
        (a->mSelector == kAudioStreamPropertyVirtualFormat || a->mSelector == kAudioStreamPropertyPhysicalFormat)) *out = true;
    return kAudioHardwareNoError;
}

// Sizes (and the data itself) come from one function so the two can never disagree.
static OSStatus Property(AudioObjectID obj, const AudioObjectPropertyAddress* a, UInt32 qualSize, const void* qual,
                         UInt32 inSize, UInt32* outSize, void* out, Boolean wantData) {
    #define PUT(type, value, count_) do { UInt32 need = (UInt32)(sizeof(type) * (count_)); \
        if (wantData) { if (inSize < need) return kAudioHardwareBadPropertySizeError; *(type*)out = (value); } *outSize = need; return kAudioHardwareNoError; } while (0)
    #define PUT_CF(str) do { if (wantData) { if (inSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError; \
        *(CFStringRef*)out = CFSTR(str); } *outSize = sizeof(CFStringRef); return kAudioHardwareNoError; } while (0)
    #define PUT_IDS(ids, n) do { UInt32 need = (UInt32)(sizeof(AudioObjectID) * (n)); UInt32 give = wantData ? (inSize < need ? inSize / sizeof(AudioObjectID) : (n)) : (n); \
        if (wantData) memcpy(out, ids, give * sizeof(AudioObjectID)); *outSize = (UInt32)(give * sizeof(AudioObjectID)); return kAudioHardwareNoError; } while (0)

    switch (a->mSelector) {
#ifdef WHOPRRR_SOUND
    case kAudioObjectPropertyCustomPropertyInfoList:
        *outSize = sizeof(kSoundCustomInfo);
        if (wantData) {
            if (inSize < *outSize) return kAudioHardwareBadPropertySizeError;
            memcpy(out, kSoundCustomInfo, *outSize);
        }
        return noErr;
    case kSoundDiagnostics:
        *outSize = sizeof(CFArrayRef);
        if (!wantData) return noErr;
        if (inSize < *outSize) return kAudioHardwareBadPropertySizeError;
        CFArrayRef diagnostics = CopySoundDiagnostics();
        if (!diagnostics) return kAudioHardwareUnspecifiedError;
        *(CFArrayRef*)out = diagnostics;
        return noErr;
    case kSoundVolumeState:
        if (!wantData) { *outSize = sizeof(CFPropertyListRef); return noErr; }
        if (inSize < sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
        PUT(CFPropertyListRef, CopySoundVolume(), 1);
    case kAudioControlPropertyScope: PUT(AudioObjectPropertyScope, kAudioObjectPropertyScopeOutput, 1);
    case kAudioControlPropertyElement: PUT(AudioObjectPropertyElement, kAudioObjectPropertyElementMain, 1);
    case kAudioBooleanControlPropertyValue: {
        SInt64 mute = ReadSoundVolumeControls().mute;
        if (mute < 0) return kAudioHardwareUnknownPropertyError;
        PUT(UInt32, mute > 0, 1);
    }
    case kAudioLevelControlPropertyScalarValue:
    case kAudioLevelControlPropertyDecibelValue: {
        Float32 volume = ReadSoundVolumeControls().volume;
        if (volume < 0) return kAudioHardwareUnknownPropertyError;
        PUT(Float32, a->mSelector == kAudioLevelControlPropertyScalarValue ? volume : SoundScalarToDB(volume), 1);
    }
    case kAudioLevelControlPropertyDecibelRange: {
        AudioValueRange range = { kMinControlDB, 0 };
        PUT(AudioValueRange, range, 1);
    }
    case kAudioLevelControlPropertyConvertScalarToDecibels:
    case kAudioLevelControlPropertyConvertDecibelsToScalar: {
        if (!wantData) { *outSize = sizeof(Float32); return noErr; }
        if (inSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
        Float32 value = *(Float32*)out;
        if (!isfinite(value)) return kAudioHardwareIllegalOperationError;
        PUT(Float32, a->mSelector == kAudioLevelControlPropertyConvertScalarToDecibels
            ? SoundScalarToDB(fminf(fmaxf(value, 0), 1)) : SoundDBToScalar(value), 1);
    }
    case kSoundGainTable: {
        if (!wantData) { *outSize = sizeof(CFPropertyListRef); return noErr; }
        if (inSize < sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
        pthread_mutex_lock(&gMutex);
        CFDictionaryRef value = gGainTable ? CFRetain(gGainTable) :
            CFDictionaryCreate(NULL, NULL, NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        pthread_mutex_unlock(&gMutex);
        PUT(CFPropertyListRef, value, 1);
    }
#endif
#ifndef WHOPRRR_SOUND
    case kAudioControlPropertyScope: PUT(AudioObjectPropertyScope, kAudioObjectPropertyScopeInput, 1);
    case kAudioControlPropertyElement: PUT(AudioObjectPropertyElement, kAudioObjectPropertyElementMain, 1);
    case kAudioSelectorControlPropertyCurrentItem:
    case kAudioSelectorControlPropertyAvailableItems: PUT(UInt32, kProcessedMicSource, 1);
    case kAudioSelectorControlPropertyItemName:
        if (wantData && (qualSize != sizeof(UInt32) || qual == NULL)) return kAudioHardwareBadPropertySizeError;
        if (wantData && *(const UInt32*)qual != kProcessedMicSource) return kAudioHardwareIllegalOperationError;
        PUT_CF(kWhopperDeviceName);
#endif
    case kAudioObjectPropertyBaseClass:
#ifndef WHOPRRR_SOUND
        if (obj == kObjectID_InputSource) PUT(AudioClassID, kAudioSelectorControlClassID, 1);
#else
        if (obj == kObjectID_Volume) PUT(AudioClassID, kAudioLevelControlClassID, 1);
        if (obj == kObjectID_Mute) PUT(AudioClassID, kAudioBooleanControlClassID, 1);
#endif
        if (obj == kObjectID_PlugIn) PUT(AudioClassID, kAudioObjectClassID, 1);
        if (obj == kObjectID_Device) PUT(AudioClassID, kAudioObjectClassID, 1);
        PUT(AudioClassID, kAudioObjectClassID, 1);
    case kAudioObjectPropertyClass:
#ifndef WHOPRRR_SOUND
        if (obj == kObjectID_InputSource) PUT(AudioClassID, kAudioDataSourceControlClassID, 1);
#else
        if (obj == kObjectID_Volume) PUT(AudioClassID, kAudioVolumeControlClassID, 1);
        if (obj == kObjectID_Mute) PUT(AudioClassID, kAudioMuteControlClassID, 1);
#endif
        if (obj == kObjectID_PlugIn) PUT(AudioClassID, kAudioPlugInClassID, 1);
        if (obj == kObjectID_Device) PUT(AudioClassID, kAudioDeviceClassID, 1);
        PUT(AudioClassID, kAudioStreamClassID, 1);
    case kAudioObjectPropertyOwner:
        if (obj == kObjectID_PlugIn) PUT(AudioObjectID, kAudioObjectUnknown, 1);
        if (obj == kObjectID_Device) PUT(AudioObjectID, kObjectID_PlugIn, 1);
        PUT(AudioObjectID, kObjectID_Device, 1);
    case kAudioObjectPropertyManufacturer: PUT_CF(kWhopperManufacturer);
    case kAudioObjectPropertyName:
        if (obj == kObjectID_Device) PUT_CF(kWhopperDeviceName);
        if (obj == kObjectID_Stream_Input) PUT_CF(kWhopperInputName);
#ifdef WHOPRRR_SOUND
        if (obj == kObjectID_Stream_Call) PUT_CF("Whoprrr Sound (calls)");
#endif
        PUT_CF(kWhopperOutputName);
    case kAudioObjectPropertyOwnedObjects:
        if (obj == kObjectID_PlugIn) { AudioObjectID ids[] = { kObjectID_Device }; PUT_IDS(ids, 1); }
        if (obj == kObjectID_Device) {
            AudioObjectID ids[5];
            UInt32 count = 0;
            if (a->mScope != kAudioObjectPropertyScopeOutput) {
                ids[count++] = kObjectID_Stream_Input;
#ifndef WHOPRRR_SOUND
                ids[count++] = kObjectID_InputSource;
#else
                ids[count++] = kObjectID_Stream_Call;
#endif
            }
            if (a->mScope != kAudioObjectPropertyScopeInput) {
                ids[count++] = kObjectID_Stream_Output;
#ifdef WHOPRRR_SOUND
                SoundVolumeControls controls = ReadSoundVolumeControls();
                if (controls.volume >= 0) ids[count++] = kObjectID_Volume;
                if (controls.mute >= 0) ids[count++] = kObjectID_Mute;
#endif
            }
            PUT_IDS(ids, count);
        }
        *outSize = 0; return kAudioHardwareNoError;
    case kAudioPlugInPropertyDeviceList: { AudioObjectID ids[] = { kObjectID_Device }; PUT_IDS(ids, 1); }
    case kAudioPlugInPropertyTranslateUIDToDevice: {
        if (qualSize != sizeof(CFStringRef) || qual == NULL) return kAudioHardwareBadPropertySizeError;
        AudioObjectID r = CFEqual(*(CFStringRef*)qual, CFSTR(kWhopperDeviceUID)) ? kObjectID_Device : kAudioObjectUnknown;
        PUT(AudioObjectID, r, 1);
    }
    case kAudioPlugInPropertyResourceBundle: PUT_CF("");

    // Device
    case kAudioDevicePropertyDeviceUID: PUT_CF(kWhopperDeviceUID);
    case kAudioDevicePropertyModelUID: PUT_CF(kWhopperModelUID);
    case kAudioDevicePropertyTransportType: PUT(UInt32, kAudioDeviceTransportTypeVirtual, 1);
    case kAudioDevicePropertyRelatedDevices: { AudioObjectID ids[] = { kObjectID_Device }; PUT_IDS(ids, 1); }
    case kAudioDevicePropertyClockDomain: PUT(UInt32, 0, 1);
    case kAudioDevicePropertyDeviceIsAlive: PUT(UInt32, 1, 1);
    case kAudioDevicePropertyDeviceIsRunning: {
#ifdef WHOPRRR_SOUND
        UInt32 v = atomic_load_explicit(&gIOClients, memory_order_relaxed) > 0;
#else
        pthread_mutex_lock(&gMutex);
        UInt32 v = gIOClients > 0;
        pthread_mutex_unlock(&gMutex);
#endif
        PUT(UInt32, v, 1);
    }
    case kAudioDevicePropertyDeviceCanBeDefaultDevice:
#ifdef WHOPRRR_SOUND
        PUT(UInt32, a->mScope == kAudioObjectPropertyScopeOutput ? 1 : 0, 1);
#else
        PUT(UInt32, a->mScope == kAudioObjectPropertyScopeInput ? 1 : 0, 1);
#endif
    case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: PUT(UInt32, 0, 1);
    case kAudioDevicePropertyLatency:
#ifdef WHOPRRR_SOUND
        if (obj == kObjectID_Device && a->mScope == kAudioObjectPropertyScopeOutput)
            PUT(UInt32, (UInt32)(atomic_load_explicit(&gOutputTiming, memory_order_relaxed) >> 32), 1);
#endif
        PUT(UInt32, 0, 1);
    case kAudioDevicePropertyStreams: {
        if (a->mScope == kAudioObjectPropertyScopeOutput) { AudioObjectID ids[] = { kObjectID_Stream_Output }; PUT_IDS(ids, 1); }
        AudioObjectID ids[] = {
            kObjectID_Stream_Input,
#ifdef WHOPRRR_SOUND
            kObjectID_Stream_Call,
#endif
            kObjectID_Stream_Output
        };
        UInt32 count = (UInt32)(sizeof(ids) / sizeof(ids[0]));
        PUT_IDS(ids, a->mScope == kAudioObjectPropertyScopeInput ? count - 1 : count);
    }
    case kAudioObjectPropertyControlList:
#ifndef WHOPRRR_SOUND
        if (a->mScope != kAudioObjectPropertyScopeOutput) {
            AudioObjectID ids[] = { kObjectID_InputSource };
            PUT_IDS(ids, 1);
        }
#else
        if (a->mScope != kAudioObjectPropertyScopeInput) {
            AudioObjectID ids[2];
            UInt32 count = 0;
            SoundVolumeControls controls = ReadSoundVolumeControls();
            if (controls.volume >= 0) ids[count++] = kObjectID_Volume;
            if (controls.mute >= 0) ids[count++] = kObjectID_Mute;
            PUT_IDS(ids, count);
        }
#endif
        *outSize = 0; return kAudioHardwareNoError;
    case kAudioDevicePropertySafetyOffset:
#ifdef WHOPRRR_SOUND
        if (a->mScope == kAudioObjectPropertyScopeOutput)
            PUT(UInt32, (UInt32)atomic_load_explicit(&gOutputTiming, memory_order_relaxed), 1);
#endif
        PUT(UInt32, 0, 1);
    case kAudioDevicePropertyNominalSampleRate: { pthread_mutex_lock(&gMutex); Float64 r = gSampleRate; pthread_mutex_unlock(&gMutex); PUT(Float64, r, 1); }
    case kAudioDevicePropertyAvailableNominalSampleRates: {
#ifdef WHOPRRR_SOUND
        UInt32 locked = atomic_load_explicit(&gSoundRateLock, memory_order_relaxed);
        if (locked) {
            AudioValueRange range = { locked, locked };
            PUT(AudioValueRange, range, 1);
        }
#endif
        UInt32 need = (UInt32)(sizeof(AudioValueRange) * kNumRates);
        if (wantData) {
            UInt32 n = inSize / sizeof(AudioValueRange); if (n > kNumRates) n = (UInt32)kNumRates;
            AudioValueRange* r = (AudioValueRange*)out;
            for (UInt32 i = 0; i < n; i++) { r[i].mMinimum = kSampleRates[i]; r[i].mMaximum = kSampleRates[i]; }
            *outSize = (UInt32)(n * sizeof(AudioValueRange));
        } else *outSize = need;
        return kAudioHardwareNoError;
    }
    case kAudioDevicePropertyIsHidden: PUT(UInt32, 0, 1);
    case kAudioDevicePropertyPreferredChannelsForStereo: {
        UInt32 need = 2 * sizeof(UInt32);
        if (wantData) { if (inSize < need) return kAudioHardwareBadPropertySizeError; ((UInt32*)out)[0] = 1; ((UInt32*)out)[1] = 2; }
        *outSize = need; return kAudioHardwareNoError;
    }
    case kAudioDevicePropertyZeroTimeStampPeriod: PUT(UInt32, kZeroTSPeriod, 1);

    // Streams
    case kAudioStreamPropertyIsActive: PUT(UInt32, 1, 1);
    case kAudioStreamPropertyDirection: PUT(UInt32, obj == kObjectID_Stream_Output ? 0 : 1, 1);
    case kAudioStreamPropertyTerminalType:
#ifdef WHOPRRR_SOUND
        if (obj == kObjectID_Stream_Call) PUT(UInt32, kAudioStreamTerminalTypeDigitalAudioInterface, 1);
#endif
        PUT(UInt32, obj == kObjectID_Stream_Output ? kAudioStreamTerminalTypeSpeaker : kAudioStreamTerminalTypeMicrophone, 1);
    case kAudioStreamPropertyStartingChannel:
#ifdef WHOPRRR_SOUND
        if (obj == kObjectID_Stream_Call) PUT(UInt32, kChannels + 1, 1);
#endif
        PUT(UInt32, 1, 1);
    case kAudioStreamPropertyVirtualFormat: case kAudioStreamPropertyPhysicalFormat: {
        pthread_mutex_lock(&gMutex); AudioStreamBasicDescription f = CurrentFormat(); pthread_mutex_unlock(&gMutex);
        PUT(AudioStreamBasicDescription, f, 1);
    }
    case kAudioStreamPropertyAvailableVirtualFormats: case kAudioStreamPropertyAvailablePhysicalFormats: {
        UInt32 need = (UInt32)(sizeof(AudioStreamRangedDescription) * kNumRates);
        if (wantData) {
            UInt32 n = inSize / sizeof(AudioStreamRangedDescription); if (n > kNumRates) n = (UInt32)kNumRates;
            AudioStreamRangedDescription* r = (AudioStreamRangedDescription*)out;
            for (UInt32 i = 0; i < n; i++) {
                pthread_mutex_lock(&gMutex); Float64 keep = gSampleRate; gSampleRate = kSampleRates[i];
                r[i].mFormat = CurrentFormat(); gSampleRate = keep; pthread_mutex_unlock(&gMutex);
                r[i].mSampleRateRange.mMinimum = kSampleRates[i]; r[i].mSampleRateRange.mMaximum = kSampleRates[i];
            }
            *outSize = (UInt32)(n * sizeof(AudioStreamRangedDescription));
        } else *outSize = need;
        return kAudioHardwareNoError;
    }
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus Q_GetPropertyDataSize(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t pid, const AudioObjectPropertyAddress* a,
                                      UInt32 qs, const void* q, UInt32* outSize) {
    (void)pid;
    if (d != gDriverRef || a == NULL || outSize == NULL) return kAudioHardwareBadObjectError;
    if (!HasProp(o, a)) return kAudioHardwareUnknownPropertyError;
#ifdef WHOPRRR_SOUND
    if (a->mSelector == kSoundMixExport) { *outSize = sizeof(CFPropertyListRef); return noErr; }
#endif
    return Property(o, a, qs, q, 0, outSize, NULL, false);
}

static OSStatus Q_GetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t pid, const AudioObjectPropertyAddress* a,
                                  UInt32 qs, const void* q, UInt32 inSize, UInt32* outSize, void* out) {
    (void)pid;
    if (d != gDriverRef || a == NULL || outSize == NULL || out == NULL) return kAudioHardwareBadObjectError;
    if (!HasProp(o, a)) return kAudioHardwareUnknownPropertyError;
#ifdef WHOPRRR_SOUND
    if (a->mSelector == kSoundMixExport) {
        if (inSize < sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
        CFPropertyListRef reply = CopySoundExport(pid);
        if (!reply) return kAudioHardwareIllegalOperationError;
        *(CFPropertyListRef*)out = reply;
        *outSize = sizeof(reply);
        return noErr;
    }
#endif
    return Property(o, a, qs, q, inSize, outSize, out, true);
}

static OSStatus Q_SetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t pid, const AudioObjectPropertyAddress* a,
                                  UInt32 qs, const void* q, UInt32 size, const void* data) {
    (void)pid; (void)qs; (void)q;
    if (d != gDriverRef || a == NULL || data == NULL) return kAudioHardwareBadObjectError;
#ifdef WHOPRRR_SOUND
    if (o == kObjectID_Device && a->mSelector == kSoundMixExport && HasProp(o, a)) {
        if (size != sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
        return SetSoundExport(pid, *(const CFPropertyListRef*)data);
    }
    if (o == kObjectID_Device && a->mSelector == kSoundGainTable) {
        if (size != sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
        return SetGainTable(*(const CFPropertyListRef*)data);
    }
    if (o == kObjectID_Device && a->mSelector == kSoundVolumeState) {
        if (size != sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
        return MirrorSoundVolume(*(const CFPropertyListRef*)data);
    }
    if (o == kObjectID_Device && a->mSelector == kSoundTiming) {
        if (size != sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
        return SetSoundTiming(*(const CFPropertyListRef*)data);
    }
    if (o == kObjectID_Device && a->mSelector == kSoundCallList) {
        if (size != sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
        return SetSoundCalls(*(const CFPropertyListRef*)data);
    }
    if (o == kObjectID_Device && a->mSelector == kSoundRate) {
        if (size != sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
        CFNumberRef number = *(const CFNumberRef*)data;
        SInt64 rate;
        if (!number || CFGetTypeID(number) != CFNumberGetTypeID() ||
            !CFNumberGetValue(number, kCFNumberSInt64Type, &rate) || (rate && !RateIsSupported((Float64)rate))) {
            return kAudioDeviceUnsupportedFormatError;
        }
        UInt32 previous = atomic_exchange_explicit(&gSoundRateLock, (UInt32)rate, memory_order_relaxed);
        if (previous != (UInt32)rate && gHost) {
            const AudioObjectPropertyAddress available = {
                kAudioDevicePropertyAvailableNominalSampleRates, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
            };
            gHost->PropertiesChanged(gHost, kObjectID_Device, 1, &available);
        }
        return noErr;
    }
    if (o == kObjectID_Volume || o == kObjectID_Mute) return RequestSoundVolume(o, a->mSelector, size, data);
#endif
    Float64 want = 0;
    if (o == kObjectID_Device && a->mSelector == kAudioDevicePropertyNominalSampleRate) {
        if (size != sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
        want = *(const Float64*)data;
    } else if (IsStream(o) &&
               (a->mSelector == kAudioStreamPropertyVirtualFormat || a->mSelector == kAudioStreamPropertyPhysicalFormat)) {
        if (size != sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
        const AudioStreamBasicDescription* f = (const AudioStreamBasicDescription*)data;
        if (f->mFormatID != kAudioFormatLinearPCM || f->mChannelsPerFrame != kChannels || f->mBitsPerChannel != 32 ||
            !(f->mFormatFlags & kAudioFormatFlagIsFloat)) return kAudioDeviceUnsupportedFormatError;
        want = f->mSampleRate;
    } else return kAudioHardwareUnknownPropertyError;
    if (!RateIsSupported(want)) return kAudioDeviceUnsupportedFormatError;
#ifdef WHOPRRR_SOUND
    UInt32 locked = atomic_load_explicit(&gSoundRateLock, memory_order_relaxed);
    if (locked && want != locked) return kAudioDeviceUnsupportedFormatError;
#endif
    return RequestDeviceChange((UInt64)want);
}

// MARK: - IO

static OSStatus Q_StartIO(AudioServerPlugInDriverRef d, AudioObjectID o, UInt32 client) {
    (void)client;
    if (d != gDriverRef || o != kObjectID_Device) return kAudioHardwareBadObjectError;
#ifdef WHOPRRR_SOUND
    LockSoundIOLifecycle();
    if (atomic_load_explicit(&gIOClients, memory_order_relaxed) == 0) {
        ResetSoundReadback();
        ResetSoundCalls();
        ResetSoundExport(atomic_load(&gExportRate), true);
        atomic_store_explicit(&gAnchorHostTime, mach_absolute_time(), memory_order_relaxed);
        atomic_fetch_add_explicit(&gTimestampSeed, 1, memory_order_release);
    }
    atomic_fetch_add_explicit(&gIOClients, 1, memory_order_relaxed);
    pthread_mutex_unlock(&gSoundIOMutex);
#else
    pthread_mutex_lock(&gMutex);
    if (gIOClients == 0) {
        memset(gRing, 0, sizeof(gRing));
        gAnchorHostTime = mach_absolute_time();
        gTimestampSeed++;
    }
    gIOClients++;
    pthread_mutex_unlock(&gMutex);
#endif
    return kAudioHardwareNoError;
}

static OSStatus Q_StopIO(AudioServerPlugInDriverRef d, AudioObjectID o, UInt32 client) {
    (void)client;
    if (d != gDriverRef || o != kObjectID_Device) return kAudioHardwareBadObjectError;
#ifdef WHOPRRR_SOUND
    LockSoundIOLifecycle();
    if (atomic_load_explicit(&gIOClients, memory_order_relaxed) > 0 &&
        atomic_fetch_sub_explicit(&gIOClients, 1, memory_order_relaxed) == 1) StopSoundExport();
    pthread_mutex_unlock(&gSoundIOMutex);
#else
    pthread_mutex_lock(&gMutex);
    if (gIOClients > 0) gIOClients--;
    pthread_mutex_unlock(&gMutex);
#endif
    return kAudioHardwareNoError;
}

static OSStatus Q_GetZeroTimeStamp(AudioServerPlugInDriverRef d, AudioObjectID o, UInt32 client, Float64* outSampleTime, UInt64* outHostTime, UInt64* outSeed) {
    // Core Audio stops IO before a configuration change can replace the anchor and seed.
    (void)client;
    if (d != gDriverRef || o != kObjectID_Device) return kAudioHardwareBadObjectError;
#ifdef WHOPRRR_SOUND
    // Start and configuration changes publish timing while IO is stopped.
    UInt64 seed = atomic_load_explicit(&gTimestampSeed, memory_order_acquire);
    UInt64 anchor = atomic_load_explicit(&gAnchorHostTime, memory_order_relaxed);
    Float64 ticks = atomic_load_explicit(&gTicksPerFrame, memory_order_relaxed);
#else
    pthread_mutex_lock(&gMutex);
    UInt64 seed = gTimestampSeed;
    UInt64 anchor = gAnchorHostTime;
    Float64 ticks = gTicksPerFrame;
    pthread_mutex_unlock(&gMutex);
#endif
    Float64 ticksPerPeriod = ticks * (Float64)kZeroTSPeriod;
    UInt64 now = mach_absolute_time();
    UInt64 periods = now > anchor ? (UInt64)((Float64)(now - anchor) / ticksPerPeriod) : 0;
    *outSampleTime = (Float64)(periods * kZeroTSPeriod);
    *outHostTime = anchor + (UInt64)((Float64)periods * ticksPerPeriod);
    *outSeed = seed;
    return kAudioHardwareNoError;
}

static OSStatus Q_WillDoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID o, UInt32 client, UInt32 op, Boolean* willDo, Boolean* inPlace) {
    (void)client;
    if (d != gDriverRef || o != kObjectID_Device) return kAudioHardwareBadObjectError;
    *willDo = (op == kAudioServerPlugInIOOperationReadInput || op == kAudioServerPlugInIOOperationWriteMix);
#ifdef WHOPRRR_SOUND
    if (op == kAudioServerPlugInIOOperationProcessOutput) *willDo = true;
#endif
    *inPlace = true;
    return kAudioHardwareNoError;
}
static OSStatus Q_BeginIOOperation(AudioServerPlugInDriverRef d, AudioObjectID o, UInt32 c, UInt32 op, UInt32 n, const AudioServerPlugInIOCycleInfo* i) {
    (void)d; (void)o; (void)c; (void)op; (void)n; (void)i; return kAudioHardwareNoError;
}
static OSStatus Q_EndIOOperation(AudioServerPlugInDriverRef d, AudioObjectID o, UInt32 c, UInt32 op, UInt32 n, const AudioServerPlugInIOCycleInfo* i) {
    (void)d; (void)o; (void)c; (void)op; (void)n; (void)i; return kAudioHardwareNoError;
}

static OSStatus Q_DoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID o, AudioObjectID stream, UInt32 client, UInt32 op, UInt32 frames,
                                const AudioServerPlugInIOCycleInfo* info, void* mainBuf, void* secondaryBuf) {
    (void)stream; (void)client; (void)secondaryBuf;
    if (d != gDriverRef || o != kObjectID_Device) return kAudioHardwareBadObjectError;
    Float32* buf = (Float32*)mainBuf;
#ifdef WHOPRRR_SOUND
    if (op == kAudioServerPlugInIOOperationProcessOutput) {
        UInt32 call = ApplySoundGain(client, buf, frames);
        if (call) SendSoundCall(client, call, buf, frames, (UInt64)(SInt64)info->mOutputTime.mSampleTime);
        return noErr;
    }
    if (op == kAudioServerPlugInIOOperationWriteMix) {
        WriteSoundReadback(buf, frames, (SInt64)info->mOutputTime.mSampleTime);
        WriteSoundExport(buf, frames, info);
    } else if (op == kAudioServerPlugInIOOperationReadInput) {
        SInt64 time = (SInt64)info->mInputTime.mSampleTime;
        if (stream == kObjectID_Stream_Call) ReadSoundCalls(buf, frames, (UInt64)time);
        else ReadSoundReadback(buf, frames, time);
    }
#else
    if (op == kAudioServerPlugInIOOperationWriteMix) {
        UInt64 t = (UInt64)info->mOutputTime.mSampleTime;
        for (UInt32 i = 0; i < frames; i++) {
            UInt32 slot = (UInt32)((t + i) & (kRingFrames - 1));
            gRing[slot * 2] = buf[i * 2]; gRing[slot * 2 + 1] = buf[i * 2 + 1];
        }
    } else if (op == kAudioServerPlugInIOOperationReadInput) {
        UInt64 t = (UInt64)info->mInputTime.mSampleTime;
        for (UInt32 i = 0; i < frames; i++) {
            UInt32 slot = (UInt32)((t + i) & (kRingFrames - 1));
            buf[i * 2] = gRing[slot * 2]; buf[i * 2 + 1] = gRing[slot * 2 + 1];
            gRing[slot * 2] = 0; gRing[slot * 2 + 1] = 0;       // consume: never replay stale audio if the app stops writing
        }
    }
#endif
    return kAudioHardwareNoError;
}
