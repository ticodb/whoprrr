#ifndef WHOPRRR_MIXER_DSP_H
#define WHOPRRR_MIXER_DSP_H

#include <CoreAudio/CoreAudioTypes.h>
#include <stdbool.h>
#include <stdint.h>

typedef struct {
    float gain;
    float target;
    float step;
    uint32_t remaining;
} WhoprrrGainRamp;

void whoprrr_gain_target(WhoprrrGainRamp *ramp, float target, uint32_t frames);
float whoprrr_gain_next(WhoprrrGainRamp *ramp);
void whoprrr_mix_add(float *left, float *right, const float *sourceLeft, const float *sourceRight,
                     uint32_t stride, uint32_t frames, WhoprrrGainRamp *ramp);

typedef struct WhoprrrMixer WhoprrrMixer;

// Each stereo tap occupies either one interleaved buffer or two mono buffers in the input list.
typedef struct {
    uint32_t firstBuffer;
    bool planar;
    float gain;
} WhoprrrTapStream;

WhoprrrMixer *whoprrr_mixer_create(const WhoprrrTapStream *streams, uint32_t count, uint32_t inputBuffers,
                                  uint32_t rampFrames, bool fadeIn);
void whoprrr_mixer_destroy(WhoprrrMixer *mixer);
void whoprrr_mixer_set_gain(WhoprrrMixer *mixer, uint32_t index, float gain);
void whoprrr_mixer_set_shared_ceiling(WhoprrrMixer *mixer, float gain);
void whoprrr_mixer_apply_shared_ceiling(WhoprrrMixer *mixer, float fallbackGain, float *left, float *right, uint32_t frames);
void whoprrr_mixer_fade_out(WhoprrrMixer *mixer);
bool whoprrr_mixer_is_faded_out(const WhoprrrMixer *mixer);
void whoprrr_mixer_mark_layout_failed(WhoprrrMixer *mixer);
bool whoprrr_mixer_layout_failed(const WhoprrrMixer *mixer);
void whoprrr_mixer_suspend(WhoprrrMixer *mixer);
bool whoprrr_mixer_is_suspended(const WhoprrrMixer *mixer);
void whoprrr_mixer_note_render(WhoprrrMixer *mixer, uint64_t uptime);
void whoprrr_mixer_set_primed(WhoprrrMixer *mixer, bool primed);
bool whoprrr_mixer_is_primed(const WhoprrrMixer *mixer);

typedef struct {
    bool callbackSeen;
    bool inputFramesSeen;
    bool stereoOutputSeen;
} WhoprrrPrimingIO;

void whoprrr_mixer_note_priming_io(WhoprrrMixer *mixer, bool hasInputFrames, bool hasStereoOutput);
WhoprrrPrimingIO whoprrr_mixer_priming_io(const WhoprrrMixer *mixer);

typedef struct {
    float driverPeak;
    float tapPeak;
} WhoprrrReadbackLevels;

void whoprrr_mixer_verify_readback(WhoprrrMixer *mixer, const AudioBufferList *input, uint32_t first,
                                   bool planar, const float *left, const float *right, uint32_t frames,
                                   uint32_t windowFrames);
uint32_t whoprrr_mixer_readback_evidence(const WhoprrrMixer *mixer);
bool whoprrr_mixer_take_readback_levels(WhoprrrMixer *mixer, WhoprrrReadbackLevels *levels);
void whoprrr_mixer_add_call(float *left, float *right, const float *call, uint32_t frames);
uint64_t whoprrr_mixer_first_render(const WhoprrrMixer *mixer);
uint32_t whoprrr_mixer_sum(WhoprrrMixer *mixer, const AudioBufferList *input,
                           float *left, float *right, uint32_t capacity);
void whoprrr_mixer_finish(WhoprrrMixer *mixer, float *left, float *right, uint32_t frames);
bool whoprrr_mixer_measure(WhoprrrMixer *mixer, const float *left, const float *right, uint32_t frames);
float whoprrr_mixer_take_peak(WhoprrrMixer *mixer);
void whoprrr_mixer_set_output_meter(WhoprrrMixer *mixer, bool enabled);
bool whoprrr_mixer_output_meter(const WhoprrrMixer *mixer);
void whoprrr_mixer_measure_output(WhoprrrMixer *mixer, const float *left, const float *right, uint32_t frames);
float whoprrr_mixer_take_output_peak(WhoprrrMixer *mixer);

typedef struct {
    uint64_t underflowFrames;
    uint64_t overflowFrames;
    uint64_t zeroFilledFrames;
    uint64_t lateCallbacks;
    uint64_t overBudgetCallbacks;
    uint64_t maxCallbackNS;
    uint64_t effectRenderFailures;
} WhoprrrRenderDiagnostics;

typedef struct {
    uint64_t count;
    uint64_t lastUptimeNS;
} WhoprrrOverloadDiagnostics;

uint64_t whoprrr_mixer_uptime_ns(void);
uint32_t whoprrr_mixer_input_frames(const WhoprrrMixer *mixer, const AudioBufferList *input);
void whoprrr_mixer_record_callback(WhoprrrMixer *mixer, uint64_t started, uint64_t finished,
                                  uint64_t expectedNS, uint32_t inputFrames, uint32_t outputFrames,
                                  uint32_t effectRenderFailures);
WhoprrrRenderDiagnostics whoprrr_mixer_take_render_diagnostics(WhoprrrMixer *mixer);
int32_t whoprrr_mixer_listen_for_overload(WhoprrrMixer *mixer, uint32_t device);
void whoprrr_mixer_remove_overload_listener(WhoprrrMixer *mixer, uint32_t device);
WhoprrrOverloadDiagnostics whoprrr_mixer_take_overloads(WhoprrrMixer *mixer);

#endif
