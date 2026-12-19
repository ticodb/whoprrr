#include "ProbeShared.h"

#include <fcntl.h>
#include <sys/mman.h>

_Static_assert(__atomic_always_lock_free(sizeof(uint32_t), 0), "Probe atomics must be lock-free");
_Static_assert(sizeof(WhoprrrProbeHeader) == 7 * sizeof(uint32_t), "Unexpected probe header layout");

int WhoprrrProbeOpen(bool writable) {
    return shm_open(WHOPRRR_PROBE_NAME, writable ? O_RDWR : O_RDONLY, 0);
}

size_t WhoprrrProbeHeaderSize(void) {
    return sizeof(WhoprrrProbeHeader);
}

bool WhoprrrProbeRead(const void *mapping, WhoprrrProbeSnapshot *snapshot) {
    const WhoprrrProbeHeader *header = mapping;
    if (atomic_load_explicit(&header->magic, memory_order_acquire) != WHOPRRR_PROBE_MAGIC) return false;
    // Sample the counter after the unlink result so the caller can look for subsequent progress.
    int32_t unlinkError = atomic_load_explicit(&header->unlinkError, memory_order_acquire);
    *snapshot = (WhoprrrProbeSnapshot){
        .openError = header->openError,
        .truncateError = header->truncateError,
        .mapError = header->mapError,
        .closeError = header->closeError,
        .unlinkError = unlinkError,
        .counter = atomic_load_explicit(&header->counter, memory_order_relaxed),
    };
    return true;
}
