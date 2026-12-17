#include "SoundRingFixtures.h"
#include "../../Sources/CMixerDSP/include/SoundRingLayout.h"
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

void *sound_ring_fixture_create(void) {
    WhoprrrSoundRingRegion *region = calloc(1, sizeof(*region));
    if (!region) return NULL;
    atomic_store(&region->header.epoch, 2);
    atomic_store(&region->header.ioRunning, 1);
    atomic_store(&region->header.sampleRate, 48000);
    return region;
}

void sound_ring_fixture_destroy(void *region) { free(region); }

static uint64_t stereo(float a, float b) {
    float samples[] = {a, b};
    uint64_t packed;
    memcpy(&packed, samples, sizeof(packed));
    return packed;
}

void sound_ring_fixture_write(void *storage, int64_t start, uint32_t count, uint32_t cycle, double frequency) {
    WhoprrrSoundRingRegion *region = storage;
    WhoprrrSoundRingHeader *h = &region->header;
    int64_t end = start + count;
    int64_t valid = atomic_load(&h->validStart);
    if (end - WhoprrrSoundRingFrames > valid) atomic_store(&h->validStart, end - WhoprrrSoundRingFrames);
    for (int64_t i = start; i < end; i++) {
        unsigned slot = i & (WhoprrrSoundRingFrames - 1);
        float signal = frequency ? sin(2 * M_PI * frequency * i / 48000) : (float)i;
        atomic_store_explicit(&region->main[slot], stereo(signal, -signal), memory_order_release);
        atomic_store_explicit(&region->call[slot], stereo(signal * 0.25f, signal * 0.5f), memory_order_release);
    }
    atomic_store(&h->cycleFrames, cycle);
    atomic_fetch_add(&h->writerHeartbeat, 1);
    atomic_store_explicit(&h->writeEnd, end, memory_order_release);
}

void sound_ring_fixture_reset(void *storage, int64_t time) {
    WhoprrrSoundRingRegion *region = storage;
    WhoprrrSoundRingHeader *h = &region->header;
    atomic_fetch_add(&h->epoch, 1);
    atomic_store(&h->validStart, time);
    atomic_store(&h->writeEnd, time);
    atomic_store(&h->cycleFrames, 0);
    atomic_store(&h->ioRunning, 1);
    atomic_fetch_add(&h->epoch, 1);
}

void sound_ring_fixture_revoke(void *storage) {
    WhoprrrSoundRingRegion *region = storage;
    atomic_store(&region->header.revoked, 1);
}

void sound_ring_fixture_stop(void *storage) {
    WhoprrrSoundRingRegion *region = storage;
    atomic_store(&region->header.ioRunning, 0);
}

void sound_ring_fixture_invalidate(void *storage, int64_t validStart) {
    WhoprrrSoundRingRegion *region = storage;
    atomic_store(&region->header.validStart, validStart);
}
