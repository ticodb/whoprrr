#include <stdbool.h>
#include <stdint.h>
void *sound_ring_fixture_create(void);
void sound_ring_fixture_destroy(void *region);
void sound_ring_fixture_write(void *region, int64_t start, uint32_t count, uint32_t cycle, double frequency);
void sound_ring_fixture_reset(void *region, int64_t time);
void sound_ring_fixture_revoke(void *region);
void sound_ring_fixture_stop(void *region);
void sound_ring_fixture_invalidate(void *region, int64_t validStart);
