// Shared ABI for the Sound driver and its read-only clients. No pointers cross
// the process boundary. Change the layout version when any field moves.
#ifndef WHOPRRR_SOUND_RING_LAYOUT_H
#define WHOPRRR_SOUND_RING_LAYOUT_H
#include <stdint.h>

enum {
    WhoprrrSoundRingMagic = 0x57534d58, // WSMX
    WhoprrrSoundRingVersion = 1,
    WhoprrrSoundRingFrames = 16384,
    WhoprrrSoundRingChannels = 2,
    WhoprrrSoundRingHeaderBytes = 16384,
    WhoprrrSoundRingNameLength = 25, // slash + 24 base32 characters
};

#ifndef __cplusplus
typedef struct {
    uint32_t magic, version, headerBytes, regionBytes, ringFrames, channels;
    _Atomic uint64_t epoch; // odd while resetting bounds, even when published
    _Atomic uint64_t sampleRate;
    _Atomic int64_t validStart, writeEnd;
    _Atomic uint64_t anchorSequence, anchorHostTime;
    _Atomic int64_t anchorSampleTime;
    _Atomic uint32_t cycleFrames;
    _Atomic uint64_t writerHeartbeat;
    _Atomic uint32_t ioRunning, revoked, callActive;
    _Atomic uint64_t cycles, gapFrames, resets;
} WhoprrrSoundRingHeader;

typedef struct {
    WhoprrrSoundRingHeader header;
    unsigned char reserved[WhoprrrSoundRingHeaderBytes - sizeof(WhoprrrSoundRingHeader)];
    _Atomic uint64_t main[WhoprrrSoundRingFrames];
    _Atomic uint64_t call[WhoprrrSoundRingFrames];
} WhoprrrSoundRingRegion;

_Static_assert(sizeof(WhoprrrSoundRingRegion) == 278528, "unexpected Sound ring size");
_Static_assert(__atomic_always_lock_free(8, 0), "the Sound ring requires lock-free stereo samples");
#endif
#endif
