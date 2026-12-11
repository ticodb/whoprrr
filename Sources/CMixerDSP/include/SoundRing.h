#ifndef WHOPRRR_SOUND_RING_H
#define WHOPRRR_SOUND_RING_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct WhoprrrSoundRingReader WhoprrrSoundRingReader;

typedef struct {
    uint64_t heartbeat, epoch, writerCycles, writerGapFrames, writerResets;
    uint32_t cycleFrames;
    bool running, revoked;
} WhoprrrSoundRingStatus;

typedef struct {
    uint64_t underflowFrames, overrunFrames, epochChanges;
    uint64_t activeCallbacks, resamplerNS, maxResamplerNS;
    uint32_t fillFrames;
} WhoprrrSoundRingStats;

// Opens a named region with PROT_READ and validates the full ABI.
const void *whoprrr_sound_ring_map(const char *name);
void whoprrr_sound_ring_unmap(const void *region);
WhoprrrSoundRingStatus whoprrr_sound_ring_status(const void *region);

WhoprrrSoundRingReader *whoprrr_sound_ring_reader_create(const void *region);
void whoprrr_sound_ring_reader_destroy(WhoprrrSoundRingReader *reader);
// Off the callback, before starting the physical device. The cursor survives output changes.
void whoprrr_sound_ring_configure(WhoprrrSoundRingReader *reader, double outputRate,
                                 uint32_t outputFrames, uint32_t driverFrames);
uint32_t whoprrr_sound_ring_delay(const WhoprrrSoundRingReader *reader);
uint32_t whoprrr_sound_ring_render(WhoprrrSoundRingReader *reader, double rateScalar,
                                  float *left, float *right, float *call, uint32_t frames);
bool whoprrr_sound_ring_can_play(const WhoprrrSoundRingReader *reader);
WhoprrrSoundRingStats whoprrr_sound_ring_stats(WhoprrrSoundRingReader *reader);

#endif
