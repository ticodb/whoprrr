#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdatomic.h>
#include <unistd.h>
#include <string.h>
#include <mach/mach_time.h>

enum { playbackBus = 0, captureBus = 1 };

typedef struct {
    AudioUnit unit;
    _Atomic UInt32 inputCallbacks, outputCallbacks, inputFrames;
    _Atomic OSStatus renderError;
    _Atomic UInt64 firstInput;
    double phase;
    double step;
    float amplitude;
} Probe;

static void check(OSStatus status, const char *operation) {
    if (status != noErr) {
        fprintf(stderr, "%s failed: %d\n", operation, (int)status);
        exit(2);
    }
}

#define CHECK(op) check((op), #op)

static CFStringRef deviceString(AudioObjectID id, AudioObjectPropertySelector selector) {
    AudioObjectPropertyAddress address = {selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    CFStringRef result = NULL;
    UInt32 size = sizeof(result);
    if (AudioObjectGetPropertyData(id, &address, 0, NULL, &size, &result) != noErr) return NULL;
    return result;
}

static AudioObjectID findDevice(const char *name, AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress address = {
        kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
    };
    UInt32 size = 0;
    CHECK(AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &address, 0, NULL, &size));
    AudioObjectID *devices = malloc(size);
    if (!devices) exit(2);
    CHECK(AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, NULL, &size, devices));
    CFStringRef target = CFStringCreateWithCString(NULL, name, kCFStringEncodingUTF8);
    AudioObjectID match = kAudioObjectUnknown;
    for (UInt32 i = 0; i < size / sizeof(*devices); i++) {
        CFStringRef displayName = deviceString(devices[i], kAudioObjectPropertyName);
        CFStringRef uid = deviceString(devices[i], kAudioDevicePropertyDeviceUID);
        Boolean found = (displayName && CFEqual(target, displayName)) || (uid && CFEqual(target, uid));
        if (displayName) CFRelease(displayName);
        if (uid) CFRelease(uid);
        if (!found) continue;
        AudioObjectPropertyAddress streams = {kAudioDevicePropertyStreams, scope, kAudioObjectPropertyElementMain};
        UInt32 streamBytes = 0;
        if (AudioObjectGetPropertyDataSize(devices[i], &streams, 0, NULL, &streamBytes) == noErr && streamBytes) {
            match = devices[i];
            break;
        }
    }
    CFRelease(target);
    free(devices);
    if (match == kAudioObjectUnknown) {
        fprintf(stderr, "Device not found in requested direction: %s\n", name);
        exit(2);
    }
    return match;
}

static OSStatus capture(void *context, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
                        UInt32 bus, UInt32 frames, AudioBufferList *unused) {
    (void)bus;
    (void)unused;
    Probe *probe = context;
    AudioBufferList buffer = { .mNumberBuffers = 1, .mBuffers = {{1, 0, NULL}} };
    OSStatus status = AudioUnitRender(probe->unit, flags, time, captureBus, frames, &buffer);
    if (status == noErr) {
        if (atomic_fetch_add(&probe->inputCallbacks, 1) == 0) atomic_store(&probe->firstInput, mach_absolute_time());
        atomic_fetch_add(&probe->inputFrames, frames);
    } else {
        atomic_store(&probe->renderError, status);
    }
    return status;
}

static OSStatus playback(void *context, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
                         UInt32 bus, UInt32 frames, AudioBufferList *buffers) {
    (void)flags;
    (void)time;
    (void)bus;
    Probe *probe = context;
    atomic_fetch_add(&probe->outputCallbacks, 1);
    Float32 *samples = buffers->mBuffers[0].mData;
    if (!samples || buffers->mBuffers[0].mDataByteSize < frames * sizeof(*samples)) return kAudio_ParamError;
    for (UInt32 i = 0; i < frames; i++) {
        samples[i] = probe->amplitude * sin(probe->phase);
        probe->phase += probe->step;
        if (probe->phase >= 2 * M_PI) probe->phase -= 2 * M_PI;
    }
    return noErr;
}

static AudioObjectID currentDevice(AudioUnit unit, AudioUnitElement bus) {
    AudioObjectID id = kAudioObjectUnknown;
    UInt32 size = sizeof(id);
    CHECK(AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, bus, &id, &size));
    return id;
}

int main(int argc, char **argv) {
    if (!getenv("WHOPRRR_HAL_TESTS") || strcmp(getenv("WHOPRRR_HAL_TESTS"), "1") != 0) {
        fprintf(stderr, "Set WHOPRRR_HAL_TESTS=1 to open the microphone and speaker.\n");
        return 2;
    }
    if (argc < 4 || argc > 5 || (argc == 5 && strcmp(argv[4], "--tone") != 0)) {
        fprintf(stderr, "Usage: %s SECONDS INPUT_NAME_OR_UID OUTPUT_NAME_OR_UID [--tone]\n", argv[0]);
        return 2;
    }
    char *end;
    long seconds = strtol(argv[1], &end, 10);
    if (*end || seconds < 1 || seconds > 60) return 2;
    AudioObjectID input = findDevice(argv[2], kAudioObjectPropertyScopeInput);
    AudioObjectID output = findDevice(argv[3], kAudioObjectPropertyScopeOutput);
    printf("pid=%d requested input=%u, output=%u\n", getpid(), input, output);
    fflush(stdout);
    AudioComponentDescription description = {
        kAudioUnitType_Output, kAudioUnitSubType_VoiceProcessingIO, kAudioUnitManufacturer_Apple, 0, 0
    };
    AudioComponent component = AudioComponentFindNext(NULL, &description);
    if (!component) return 2;
    UInt64 started = mach_absolute_time();
    Probe probe = {0};
    CHECK(AudioComponentInstanceNew(component, &probe.unit));
    CHECK(AudioUnitSetProperty(probe.unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                               captureBus, &input, sizeof(input)));
    CHECK(AudioUnitSetProperty(probe.unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                               playbackBus, &output, sizeof(output)));

    AURenderCallbackStruct inputCallback = {capture, &probe};
    AURenderCallbackStruct outputCallback = {playback, &probe};
    CHECK(AudioUnitSetProperty(probe.unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global,
                               captureBus, &inputCallback, sizeof(inputCallback)));
    CHECK(AudioUnitSetProperty(probe.unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input,
                               playbackBus, &outputCallback, sizeof(outputCallback)));

    AudioStreamBasicDescription format = {
        .mSampleRate = 48000, .mFormatID = kAudioFormatLinearPCM, .mFormatFlags = kAudioFormatFlagsNativeFloatPacked,
        .mBytesPerPacket = 4, .mFramesPerPacket = 1, .mBytesPerFrame = 4, .mChannelsPerFrame = 1, .mBitsPerChannel = 32,
    };
    CHECK(AudioUnitSetProperty(probe.unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output,
                               captureBus, &format, sizeof(format)));
    CHECK(AudioUnitSetProperty(probe.unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input,
                               playbackBus, &format, sizeof(format)));
    probe.step = 2 * M_PI * 440 / format.mSampleRate;
    probe.amplitude = argc == 5 ? 0.01f : 0;

    CHECK(AudioUnitInitialize(probe.unit));
    CHECK(AudioOutputUnitStart(probe.unit));
    Boolean matched = true;
    AudioObjectID previousInput = 0, previousOutput = 0;
    for (long i = 0; i < seconds; i++) {
        for (int poll = 0; poll < 10; poll++) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, false);
            AudioObjectID actualInput = currentDevice(probe.unit, captureBus);
            AudioObjectID actualOutput = currentDevice(probe.unit, playbackBus);
            if (actualInput != previousInput || actualOutput != previousOutput) {
                printf("active input=%u, output=%u\n", actualInput, actualOutput);
                previousInput = actualInput;
                previousOutput = actualOutput;
            }
            matched &= actualInput == input && actualOutput == output;
        }
    }
    CHECK(AudioOutputUnitStop(probe.unit));
    CHECK(AudioUnitUninitialize(probe.unit));
    CHECK(AudioComponentInstanceDispose(probe.unit));
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    UInt64 firstInput = atomic_load(&probe.firstInput);
    double firstMs = firstInput ? (double)(firstInput - started) * timebase.numer / timebase.denom / 1e6 : -1;
    printf("input callbacks=%u frames=%u, output callbacks=%u, first input=%.0f ms, render error=%d\n",
           atomic_load(&probe.inputCallbacks), atomic_load(&probe.inputFrames),
           atomic_load(&probe.outputCallbacks), firstMs, (int)atomic_load(&probe.renderError));
    return matched && atomic_load(&probe.inputCallbacks) && atomic_load(&probe.outputCallbacks)
        && !atomic_load(&probe.renderError) ? 0 : 1;
}
