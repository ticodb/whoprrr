#ifndef WHOPRRR_PROBE_SHARED_H
#define WHOPRRR_PROBE_SHARED_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdatomic.h>

#define WHOPRRR_PROBE_NAME "/whoprrr-sound-proof-v1"
#define WHOPRRR_PROBE_MAGIC 0x57535031u

typedef struct {
    _Atomic uint32_t magic;
    int32_t openError, truncateError, mapError, closeError;
    _Atomic int32_t unlinkError; // -1 until attempted
    _Atomic uint32_t counter;
} WhoprrrProbeHeader;

typedef struct {
    int32_t openError, truncateError, mapError, closeError, unlinkError;
    uint32_t counter;
} WhoprrrProbeSnapshot;

int WhoprrrProbeOpen(bool writable);
size_t WhoprrrProbeHeaderSize(void);
bool WhoprrrProbeRead(const void *mapping, WhoprrrProbeSnapshot *snapshot);

#endif
