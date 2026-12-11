#include "MixerDSP.h"
#include <CoreAudio/AudioHardware.h>
#include <time.h>
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

_Static_assert(__atomic_always_lock_free(sizeof(float), 0), "Gain targets must be lock-free");
_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2, "Render timestamp must be lock-free");
_Static_assert(ATOMIC_BOOL_LOCK_FREE == 2, "Mixer flags must be lock-free");

void whoprrr_gain_target(WhoprrrGainRamp *ramp, float target, uint32_t frames) {
    if (ramp->target == target) return;
    ramp->target = target;
    ramp->remaining = frames;
    ramp->step = frames ? (target - ramp->gain) / (float)frames : 0;
    if (!frames) ramp->gain = target;
}

float whoprrr_gain_next(WhoprrrGainRamp *ramp) {
    if (ramp->remaining && --ramp->remaining) ramp->gain += ramp->step;
    else ramp->gain = ramp->target;
    return ramp->gain;
}

void whoprrr_mix_add(float *left, float *right, const float *sourceLeft, const float *sourceRight,
                     uint32_t stride, uint32_t frames, WhoprrrGainRamp *ramp) {
    for (uint32_t i = 0; i < frames; i++) {
        float gain = whoprrr_gain_next(ramp);
        if (gain != 0) {
            left[i] += sourceLeft[i * stride] * gain;
            right[i] += sourceRight[i * stride] * gain;
        }
    }
}

typedef struct {
    WhoprrrTapStream stream;
    _Atomic(float) target;
    WhoprrrGainRamp ramp;
} MixerChannel;

struct WhoprrrMixer {
    uint32_t count;
    uint32_t inputBuffers;
    uint32_t rampFrames;
    _Atomic(float) sharedCeilingTarget;
    _Atomic(float) masterTarget;
    _Atomic(float) peak;
    _Atomic(float) outputPeak;
    atomic_bool measuresOutputPeak;
    atomic_bool faded;
    atomic_bool badLayout;
    atomic_bool suspended;
    atomic_bool primed;
    atomic_uint primingIO;
    atomic_uint readbackEvidence;
    atomic_ullong readbackLevels;
    WhoprrrReadbackLevels readbackWindow;
    uint32_t readbackFrames;
    atomic_ullong firstRender;
    uint64_t previousCallbackStart, previousExpectedNS; // IOProc only
    atomic_ullong underflowFrames, overflowFrames, zeroFilledFrames;
    atomic_ullong lateCallbacks, overBudgetCallbacks, maxCallbackNS, effectRenderFailures;
    atomic_ullong overloads, lastOverloadNS;
    WhoprrrGainRamp master;
    WhoprrrGainRamp sharedCeiling;
    MixerChannel channels[];
};

WhoprrrMixer *whoprrr_mixer_create(const WhoprrrTapStream *streams, uint32_t count, uint32_t inputBuffers,
                                  uint32_t rampFrames, bool fadeIn) {
    WhoprrrMixer *mixer = calloc(1, sizeof(*mixer) + count * sizeof(MixerChannel));
    if (!mixer) return NULL;
    mixer->count = count;
    mixer->inputBuffers = inputBuffers;
    mixer->rampFrames = rampFrames;
    atomic_init(&mixer->sharedCeilingTarget, 1);
    atomic_init(&mixer->masterTarget, 1);
    atomic_init(&mixer->peak, 0);
    atomic_init(&mixer->outputPeak, 0);
    atomic_init(&mixer->measuresOutputPeak, false);
    atomic_init(&mixer->faded, false);
    atomic_init(&mixer->badLayout, false);
    atomic_init(&mixer->suspended, false);
    atomic_init(&mixer->primed, false);
    atomic_init(&mixer->primingIO, 0);
    atomic_init(&mixer->readbackEvidence, 0);
    atomic_init(&mixer->readbackLevels, UINT64_MAX);
    atomic_init(&mixer->firstRender, 0);
    atomic_init(&mixer->underflowFrames, 0);
    atomic_init(&mixer->overflowFrames, 0);
    atomic_init(&mixer->zeroFilledFrames, 0);
    atomic_init(&mixer->lateCallbacks, 0);
    atomic_init(&mixer->overBudgetCallbacks, 0);
    atomic_init(&mixer->maxCallbackNS, 0);
    atomic_init(&mixer->effectRenderFailures, 0);
    atomic_init(&mixer->overloads, 0);
    atomic_init(&mixer->lastOverloadNS, 0);
    float start = fadeIn ? 0 : 1;
    mixer->master = (WhoprrrGainRamp){.gain = start, .target = start};
    mixer->sharedCeiling = (WhoprrrGainRamp){.gain = 1, .target = 1};
    for (uint32_t i = 0; i < count; i++) {
        MixerChannel *channel = &mixer->channels[i];
        channel->stream = streams[i];
        channel->ramp = (WhoprrrGainRamp){.gain = streams[i].gain, .target = streams[i].gain};
        atomic_init(&channel->target, streams[i].gain);
    }
    return mixer;
}

void whoprrr_mixer_destroy(WhoprrrMixer *mixer) { free(mixer); }

void whoprrr_mixer_set_gain(WhoprrrMixer *mixer, uint32_t index, float gain) {
    if (index < mixer->count) atomic_store_explicit(&mixer->channels[index].target, gain, memory_order_relaxed);
}

void whoprrr_mixer_set_shared_ceiling(WhoprrrMixer *mixer, float gain) {
    atomic_store_explicit(&mixer->sharedCeilingTarget, gain, memory_order_relaxed);
}

void whoprrr_mixer_apply_shared_ceiling(WhoprrrMixer *mixer, float fallbackGain, float *left, float *right, uint32_t frames) {
    float target = fminf(fallbackGain, atomic_load_explicit(&mixer->sharedCeilingTarget, memory_order_relaxed));
    WhoprrrGainRamp *ramp = &mixer->sharedCeiling;
    // Enforce tighter limits on the first sample. Only relax the ceiling gradually.
    whoprrr_gain_target(ramp, target, target > ramp->gain ? mixer->rampFrames : 0);
    if (ramp->remaining) {
        // Rounding in the ramp's repeated additions must never exceed the ceiling.
        for (uint32_t i = 0; i < frames; i++) {
            float gain = fminf(whoprrr_gain_next(ramp), target);
            ramp->gain = gain;
            left[i] *= gain;
            right[i] *= gain;
        }
    } else if (target < 1) {
        for (uint32_t i = 0; i < frames; i++) {
            left[i] *= target;
            right[i] *= target;
        }
    }
}

void whoprrr_mixer_fade_out(WhoprrrMixer *mixer) {
    atomic_store_explicit(&mixer->masterTarget, 0, memory_order_relaxed);
}

bool whoprrr_mixer_is_faded_out(const WhoprrrMixer *mixer) {
    return atomic_load_explicit(&mixer->faded, memory_order_relaxed);
}

void whoprrr_mixer_mark_layout_failed(WhoprrrMixer *mixer) {
    atomic_store_explicit(&mixer->badLayout, true, memory_order_relaxed);
}

bool whoprrr_mixer_layout_failed(const WhoprrrMixer *mixer) {
    return atomic_load_explicit(&mixer->badLayout, memory_order_relaxed);
}

void whoprrr_mixer_suspend(WhoprrrMixer *mixer) {
    atomic_store_explicit(&mixer->suspended, true, memory_order_relaxed);
}

bool whoprrr_mixer_is_suspended(const WhoprrrMixer *mixer) {
    return atomic_load_explicit(&mixer->suspended, memory_order_relaxed);
}

void whoprrr_mixer_set_primed(WhoprrrMixer *mixer, bool primed) {
    atomic_store_explicit(&mixer->primed, primed, memory_order_relaxed);
}

bool whoprrr_mixer_is_primed(const WhoprrrMixer *mixer) {
    return atomic_load_explicit(&mixer->primed, memory_order_relaxed);
}

enum {
    primingCallback = 1u << 0,
    primingInputFrames = 1u << 1,
    primingStereoOutput = 1u << 2,
};

void whoprrr_mixer_note_priming_io(WhoprrrMixer *mixer, bool hasInputFrames, bool hasStereoOutput) {
    // Only the IOProc writes this, and only before its first confirmed render.
    unsigned int seen = atomic_load_explicit(&mixer->primingIO, memory_order_relaxed);
    unsigned int updated = seen | primingCallback;
    if (hasInputFrames) updated |= primingInputFrames;
    if (hasStereoOutput) updated |= primingStereoOutput;
    if (updated != seen) atomic_store_explicit(&mixer->primingIO, updated, memory_order_relaxed);
}

WhoprrrPrimingIO whoprrr_mixer_priming_io(const WhoprrrMixer *mixer) {
    unsigned int seen = atomic_load_explicit(&mixer->primingIO, memory_order_relaxed);
    return (WhoprrrPrimingIO){
        .callbackSeen = (seen & primingCallback) != 0,
        .inputFramesSeen = (seen & primingInputFrames) != 0,
        .stereoOutputSeen = (seen & primingStereoOutput) != 0,
    };
}

void whoprrr_mixer_verify_readback(WhoprrrMixer *mixer, const AudioBufferList *input, uint32_t first,
                                   bool planar, const float *left, const float *right, uint32_t frames,
                                   uint32_t windowFrames) {
    if (first >= input->mNumberBuffers || (planar && first + 1 >= input->mNumberBuffers)) return;
    const AudioBuffer *l = &input->mBuffers[first];
    const AudioBuffer *r = planar ? l + 1 : l;
    const uint32_t stride = planar ? 1 : 2;
    const uint32_t bytes = frames * stride * sizeof(float);
    if (l->mNumberChannels != stride || r->mNumberChannels != stride ||
        !l->mData || !r->mData || l->mDataByteSize < bytes || r->mDataByteSize < bytes) return;
    const float *tapLeft = l->mData;
    const float *tapRight = planar ? r->mData : tapLeft + 1;
    bool matches = true;
    float driverPeak = 0, tapPeak = 0;
    for (uint32_t i = 0; i < frames; i++) {
        const float lSample = tapLeft[i * stride], rSample = tapRight[i * stride];
        matches &= lSample == left[i] && rSample == right[i];
        if (!isfinite(lSample) || !isfinite(rSample) || !isfinite(left[i]) || !isfinite(right[i])) {
            atomic_fetch_or_explicit(&mixer->readbackEvidence, 2, memory_order_relaxed);
            return;
        }
        driverPeak = fmaxf(driverPeak, fmaxf(fabsf(left[i]), fabsf(right[i])));
        tapPeak = fmaxf(tapPeak, fmaxf(fabsf(lSample), fabsf(rSample)));
    }
    if (driverPeak > 0 || tapPeak > 0)
        atomic_fetch_or_explicit(&mixer->readbackEvidence, matches ? 1 : 2, memory_order_relaxed);

    mixer->readbackWindow.driverPeak = fmaxf(mixer->readbackWindow.driverPeak, driverPeak);
    mixer->readbackWindow.tapPeak = fmaxf(mixer->readbackWindow.tapPeak, tapPeak);
    mixer->readbackFrames += frames;
    if (mixer->readbackFrames < windowFrames) return;

    // Publish both peaks from the same window in one lock-free store. UINT64_MAX is never two finite peaks.
    uint64_t packed;
    _Static_assert(sizeof(packed) == sizeof(mixer->readbackWindow), "Readback levels must fit one atomic");
    memcpy(&packed, &mixer->readbackWindow, sizeof(packed));
    atomic_store_explicit(&mixer->readbackLevels, packed, memory_order_relaxed);
    mixer->readbackWindow = (WhoprrrReadbackLevels){0};
    mixer->readbackFrames = 0;
}

bool whoprrr_mixer_take_readback_levels(WhoprrrMixer *mixer, WhoprrrReadbackLevels *levels) {
    const uint64_t packed = atomic_exchange_explicit(&mixer->readbackLevels, UINT64_MAX, memory_order_relaxed);
    if (packed == UINT64_MAX) return false;
    memcpy(levels, &packed, sizeof(packed));
    return true;
}

uint32_t whoprrr_mixer_readback_evidence(const WhoprrrMixer *mixer) {
    return atomic_load_explicit(&mixer->readbackEvidence, memory_order_relaxed);
}

static float mix_call_sample(float media, float call) {
    const float voice = isfinite(call) ? fminf(1, fmaxf(-1, call)) : 0;
    const float music = isfinite(media) ? media : 0;
    return fminf(1 - voice, fmaxf(-1 - voice, music)) + voice;
}

void whoprrr_mixer_add_call(float *left, float *right, const float *call, uint32_t frames) {
    for (uint32_t i = 0; i < frames; i++) {
        left[i] = mix_call_sample(left[i], call[i * 2]);
        right[i] = mix_call_sample(right[i], call[i * 2 + 1]);
    }
}

void whoprrr_mixer_note_render(WhoprrrMixer *mixer, uint64_t uptime) {
    atomic_store_explicit(&mixer->firstRender, uptime, memory_order_relaxed);
}

uint64_t whoprrr_mixer_first_render(const WhoprrrMixer *mixer) {
    return atomic_load_explicit(&mixer->firstRender, memory_order_relaxed);
}

static uint32_t buffer_frames(const AudioBuffer *left, const AudioBuffer *right,
                              uint32_t stride, uint32_t capacity) {
    uint32_t bytes = left->mDataByteSize < right->mDataByteSize ? left->mDataByteSize : right->mDataByteSize;
    uint32_t frames = bytes / (stride * sizeof(float));
    return frames < capacity ? frames : capacity;
}

uint64_t whoprrr_mixer_uptime_ns(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

uint32_t whoprrr_mixer_input_frames(const WhoprrrMixer *mixer, const AudioBufferList *input) {
    if (!mixer->count || input->mNumberBuffers != mixer->inputBuffers) return 0;
    WhoprrrTapStream stream = mixer->channels[0].stream;
    const AudioBuffer *left = &input->mBuffers[stream.firstBuffer];
    const AudioBuffer *right = stream.planar ? left + 1 : left;
    uint32_t stride = stream.planar ? 1 : 2;
    if (left->mNumberChannels != stride || right->mNumberChannels != stride || !left->mData || !right->mData) return 0;
    return buffer_frames(left, right, stride, UINT32_MAX);
}

void whoprrr_mixer_record_callback(WhoprrrMixer *mixer, uint64_t started, uint64_t finished,
                                  uint64_t expectedNS, uint32_t inputFrames, uint32_t outputFrames,
                                  uint32_t effectRenderFailures) {
    uint64_t previous = mixer->previousCallbackStart;
    uint64_t period = mixer->previousExpectedNS;
    mixer->previousCallbackStart = started;
    mixer->previousExpectedNS = expectedNS;
    // Allow normal wakeup jitter while catching a missing callback period.
    uint64_t tolerance = period / 2 > 1000000 ? period / 2 : 1000000;
    if (previous && period && started - previous > period + tolerance) {
        atomic_fetch_add_explicit(&mixer->lateCallbacks, 1, memory_order_relaxed);
    }
    uint64_t elapsed = finished - started;
    if (expectedNS && elapsed > expectedNS) {
        atomic_fetch_add_explicit(&mixer->overBudgetCallbacks, 1, memory_order_relaxed);
    }
    unsigned long long peak = atomic_load_explicit(&mixer->maxCallbackNS, memory_order_relaxed);
    while (elapsed > peak &&
           !atomic_compare_exchange_strong_explicit(&mixer->maxCallbackNS, &peak, elapsed,
                                                     memory_order_relaxed, memory_order_relaxed)) {}
    if (inputFrames < outputFrames) {
        // HAL delivers PCM buffers here. Missing buffer frames can be measured, but
        // zeros already written by the driver are indistinguishable from real silence.
        uint32_t missing = outputFrames - inputFrames;
        atomic_fetch_add_explicit(&mixer->underflowFrames, missing, memory_order_relaxed);
        atomic_fetch_add_explicit(&mixer->zeroFilledFrames, missing, memory_order_relaxed);
    } else if (inputFrames > outputFrames && outputFrames) {
        atomic_fetch_add_explicit(&mixer->overflowFrames, inputFrames - outputFrames, memory_order_relaxed);
    }
    if (effectRenderFailures) {
        atomic_fetch_add_explicit(&mixer->effectRenderFailures, effectRenderFailures, memory_order_relaxed);
    }
}

WhoprrrRenderDiagnostics whoprrr_mixer_take_render_diagnostics(WhoprrrMixer *mixer) {
    return (WhoprrrRenderDiagnostics){
        .underflowFrames = atomic_exchange_explicit(&mixer->underflowFrames, 0, memory_order_relaxed),
        .overflowFrames = atomic_exchange_explicit(&mixer->overflowFrames, 0, memory_order_relaxed),
        .zeroFilledFrames = atomic_exchange_explicit(&mixer->zeroFilledFrames, 0, memory_order_relaxed),
        .lateCallbacks = atomic_exchange_explicit(&mixer->lateCallbacks, 0, memory_order_relaxed),
        .overBudgetCallbacks = atomic_exchange_explicit(&mixer->overBudgetCallbacks, 0, memory_order_relaxed),
        .maxCallbackNS = atomic_exchange_explicit(&mixer->maxCallbackNS, 0, memory_order_relaxed),
        .effectRenderFailures = atomic_exchange_explicit(&mixer->effectRenderFailures, 0, memory_order_relaxed),
    };
}

static const AudioObjectPropertyAddress overloadAddress = {
    kAudioDeviceProcessorOverload, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain,
};

static OSStatus note_overload(AudioObjectID device, UInt32 count, const AudioObjectPropertyAddress *addresses,
                              void *context) {
    (void)device;
    WhoprrrMixer *mixer = context;
    for (UInt32 i = 0; i < count; i++) {
        if (addresses[i].mSelector != kAudioDeviceProcessorOverload) continue;
        atomic_store_explicit(&mixer->lastOverloadNS, whoprrr_mixer_uptime_ns(), memory_order_relaxed);
        atomic_fetch_add_explicit(&mixer->overloads, 1, memory_order_release);
    }
    return noErr;
}

int32_t whoprrr_mixer_listen_for_overload(WhoprrrMixer *mixer, uint32_t device) {
    return AudioObjectAddPropertyListener(device, &overloadAddress, note_overload, mixer);
}

void whoprrr_mixer_remove_overload_listener(WhoprrrMixer *mixer, uint32_t device) {
    AudioObjectRemovePropertyListener(device, &overloadAddress, note_overload, mixer);
}

WhoprrrOverloadDiagnostics whoprrr_mixer_take_overloads(WhoprrrMixer *mixer) {
    uint64_t count = atomic_exchange_explicit(&mixer->overloads, 0, memory_order_acquire);
    return (WhoprrrOverloadDiagnostics){ count, atomic_load_explicit(&mixer->lastOverloadNS, memory_order_relaxed) };
}

static void skip_frames(WhoprrrGainRamp *ramp, uint32_t frames) {
    if (frames >= ramp->remaining) {
        ramp->gain = ramp->target;
        ramp->remaining = 0;
    } else {
        ramp->gain += ramp->step * (float)frames;
        ramp->remaining -= frames;
    }
}

uint32_t whoprrr_mixer_sum(WhoprrrMixer *mixer, const AudioBufferList *input,
                           float *left, float *right, uint32_t capacity) {
    if (input->mNumberBuffers != mixer->inputBuffers) {
        atomic_store_explicit(&mixer->badLayout, true, memory_order_relaxed);
        return 0;
    }
    uint32_t frames = 0;
    for (uint32_t i = 0; i < mixer->count; i++) {
        WhoprrrTapStream stream = mixer->channels[i].stream;
        const AudioBuffer *l = &input->mBuffers[stream.firstBuffer];
        const AudioBuffer *r = stream.planar ? l + 1 : l;
        uint32_t stride = stream.planar ? 1 : 2;
        if (l->mNumberChannels != stride || r->mNumberChannels != stride) {
            atomic_store_explicit(&mixer->badLayout, true, memory_order_relaxed);
            return 0;
        }
        uint32_t available = buffer_frames(l, r, stride, capacity);
        if (available > frames) frames = available;
    }

    memset(left, 0, frames * sizeof(float));
    memset(right, 0, frames * sizeof(float));
    for (uint32_t i = 0; i < mixer->count; i++) {
        MixerChannel *channel = &mixer->channels[i];
        WhoprrrTapStream stream = channel->stream;
        const AudioBuffer *l = &input->mBuffers[stream.firstBuffer];
        const AudioBuffer *r = stream.planar ? l + 1 : l;
        uint32_t stride = stream.planar ? 1 : 2;
        uint32_t available = (l->mData && r->mData) ? buffer_frames(l, r, stride, frames) : 0;
        float target = atomic_load_explicit(&channel->target, memory_order_relaxed);
        if (target < channel->ramp.gain) {
            channel->ramp = (WhoprrrGainRamp){.gain = target, .target = target};
        } else {
            whoprrr_gain_target(&channel->ramp, target, mixer->rampFrames);
        }
        if (available) {
            const float *sourceRight = (const float *)r->mData + (stream.planar ? 0 : 1);
            whoprrr_mix_add(left, right, l->mData, sourceRight, stride, available, &channel->ramp);
        }
        skip_frames(&channel->ramp, frames - available);
    }
    return frames;
}

void whoprrr_mixer_finish(WhoprrrMixer *mixer, float *left, float *right, uint32_t frames) {
    float target = atomic_load_explicit(&mixer->masterTarget, memory_order_relaxed);
    whoprrr_gain_target(&mixer->master, target, mixer->rampFrames);
    if (mixer->master.remaining || target != 1) {
        for (uint32_t i = 0; i < frames; i++) {
            float gain = whoprrr_gain_next(&mixer->master);
            left[i] *= gain;
            right[i] *= gain;
        }
    }
    if (!mixer->master.remaining && target == 0) atomic_store_explicit(&mixer->faded, true, memory_order_relaxed);
}

static bool measure_peak(_Atomic(float) *meter, const float *left, const float *right, uint32_t frames) {
    float peak = 0;
    for (uint32_t i = 0; i < frames; i++) peak = fmaxf(peak, fmaxf(fabsf(left[i]), fabsf(right[i])));
    float previous = atomic_load_explicit(meter, memory_order_relaxed);
    if (peak > previous) {
        // The meter can only reset this value to zero. There is just one audio writer.
        atomic_store_explicit(meter, peak, memory_order_relaxed);
    }
    return peak > 0;
}

bool whoprrr_mixer_measure(WhoprrrMixer *mixer, const float *left, const float *right, uint32_t frames) {
    return measure_peak(&mixer->peak, left, right, frames);
}

void whoprrr_mixer_set_output_meter(WhoprrrMixer *mixer, bool enabled) {
    if (atomic_exchange_explicit(&mixer->measuresOutputPeak, enabled, memory_order_relaxed) != enabled)
        atomic_store_explicit(&mixer->outputPeak, 0, memory_order_relaxed);
}

bool whoprrr_mixer_output_meter(const WhoprrrMixer *mixer) {
    return atomic_load_explicit(&mixer->measuresOutputPeak, memory_order_relaxed);
}

void whoprrr_mixer_measure_output(WhoprrrMixer *mixer, const float *left, const float *right, uint32_t frames) {
    measure_peak(&mixer->outputPeak, left, right, frames);
}

float whoprrr_mixer_take_peak(WhoprrrMixer *mixer) {
    return atomic_exchange_explicit(&mixer->peak, 0, memory_order_relaxed);
}

float whoprrr_mixer_take_output_peak(WhoprrrMixer *mixer) {
    return atomic_exchange_explicit(&mixer->outputPeak, 0, memory_order_relaxed);
}
