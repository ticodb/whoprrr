#include "SoundRing.h"
#include "SoundRingLayout.h"
#include "MixerDSP.h"
#include <fcntl.h>
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

enum { phases = 256, taps = 16, history = 7, lookAhead = taps - history - 1, guardFrames = 256 };
typedef struct { float l, r, callL, callR; } Frame;

struct WhoprrrSoundRingReader {
    const WhoprrrSoundRingRegion *region;
    double outputRate, phase, integral, smoothedFill;
    int64_t cursor;
    uint64_t epoch;
    uint32_t outputFrames, driverFrames, target, fadeFrames, fadeLeft;
    bool positioned, outputMoved;
    float coefficients[phases + 1][taps];
    Frame samples[WhoprrrSoundRingFrames + taps];
    _Atomic uint64_t underflow, overrun, epochs, callbacks, cpu, maxCPU;
    _Atomic uint32_t fill, delay;
};

const void *whoprrr_sound_ring_map(const char *name) {
    int fd = shm_open(name, O_RDONLY, 0);
    if (fd < 0) return NULL;
    struct stat info;
    const WhoprrrSoundRingRegion *region = MAP_FAILED;
    if (!fstat(fd, &info) && info.st_size == sizeof(*region) && (info.st_mode & 0777) == 0644
        && info.st_uid != geteuid()) {
        region = mmap(NULL, sizeof(*region), PROT_READ, MAP_SHARED, fd, 0);
    }
    close(fd);
    if (region == MAP_FAILED) return NULL;
    const WhoprrrSoundRingHeader *h = &region->header;
    if (h->magic != WhoprrrSoundRingMagic || h->version != WhoprrrSoundRingVersion ||
        h->headerBytes != WhoprrrSoundRingHeaderBytes || h->regionBytes != sizeof(*region) ||
        h->ringFrames != WhoprrrSoundRingFrames || h->channels != WhoprrrSoundRingChannels) {
        munmap((void *)region, sizeof(*region));
        return NULL;
    }
    return region;
}

void whoprrr_sound_ring_unmap(const void *region) {
    munmap((void *)region, sizeof(WhoprrrSoundRingRegion));
}

WhoprrrSoundRingStatus whoprrr_sound_ring_status(const void *region) {
    const WhoprrrSoundRingHeader *h = &((const WhoprrrSoundRingRegion *)region)->header;
    return (WhoprrrSoundRingStatus){
        .heartbeat = atomic_load(&h->writerHeartbeat),
        .epoch = atomic_load(&h->epoch),
        .writerCycles = atomic_load(&h->cycles),
        .writerGapFrames = atomic_load(&h->gapFrames),
        .writerResets = atomic_load(&h->resets),
        .cycleFrames = atomic_load(&h->cycleFrames),
        .running = atomic_load(&h->ioRunning),
        .revoked = atomic_load(&h->revoked),
    };
}

WhoprrrSoundRingReader *whoprrr_sound_ring_reader_create(const void *region) {
    WhoprrrSoundRingReader *r = calloc(1, sizeof(*r));
    if (!r) return NULL;
    r->region = region;
    // Precompute and normalize the Blackman-windowed sinc phases off the IO thread.
    for (unsigned p = 0; p <= phases; p++) {
        double fraction = (double)p / phases;
        double sum = 0;
        for (unsigned t = 0; t < taps; t++) {
            double x = (double)t - history - fraction;
            double sinc = x == 0 ? 1 : sin(M_PI * x) / (M_PI * x);
            double w = M_PI * x / lookAhead;
            double window = fabs(x) >= lookAhead ? 0 : 0.42 + 0.5 * cos(w) + 0.08 * cos(2 * w);
            r->coefficients[p][t] = sinc * window;
            sum += r->coefficients[p][t];
        }
        for (unsigned t = 0; t < taps; t++) r->coefficients[p][t] /= sum;
    }
    // Ensure the exact-unity fast path and neighboring interpolated phases agree.
    memset(r->coefficients[0], 0, sizeof(r->coefficients[0]));
    r->coefficients[0][history] = 1;
    memset(r->coefficients[phases], 0, sizeof(r->coefficients[phases]));
    r->coefficients[phases][history + 1] = 1;
    // calloc may defer paging until first use. Touch the callback scratch here.
    volatile unsigned char *scratch = (volatile unsigned char *)r->samples;
    for (size_t i = 0; i < sizeof(r->samples); i += 4096) scratch[i] = 0;
    return r;
}

void whoprrr_sound_ring_reader_destroy(WhoprrrSoundRingReader *r) { free(r); }

static void update_target(WhoprrrSoundRingReader *r, uint32_t driverFrames) {
    r->driverFrames = driverFrames;
    uint64_t target = (uint64_t)driverFrames + r->outputFrames + guardFrames;
    r->target = target < WhoprrrSoundRingFrames - lookAhead ? (uint32_t)target : WhoprrrSoundRingFrames - lookAhead;
    atomic_store_explicit(&r->delay, r->target + lookAhead, memory_order_relaxed);
}

void whoprrr_sound_ring_configure(WhoprrrSoundRingReader *r, double outputRate,
                                 uint32_t outputFrames, uint32_t driverFrames) {
    r->outputMoved = r->positioned;
    r->outputRate = outputRate;
    r->outputFrames = outputFrames;
    r->fadeFrames = (uint32_t)(outputRate * 0.010);
    r->integral = 0;
    update_target(r, driverFrames);
}

uint32_t whoprrr_sound_ring_delay(const WhoprrrSoundRingReader *r) {
    return atomic_load_explicit(&r->delay, memory_order_relaxed);
}

static double clamp(double value, double low, double high) {
    return fmax(low, fmin(value, high));
}

static void reposition(WhoprrrSoundRingReader *r, int64_t cursor) {
    r->cursor = cursor;
    r->phase = 0;
    r->integral = 0;
    r->smoothedFill = r->target;
    r->fadeLeft = r->fadeFrames;
    r->positioned = true;
}

static void record_max(_Atomic uint64_t *max, uint64_t value) {
    uint64_t old = atomic_load_explicit(max, memory_order_relaxed);
    while (value > old && !atomic_compare_exchange_weak_explicit(max, &old, value,
                                                               memory_order_relaxed, memory_order_relaxed)) {}
}

uint32_t whoprrr_sound_ring_render(WhoprrrSoundRingReader *r, double rateScalar,
                                  float *left, float *right, float *call, uint32_t frames) {
    const WhoprrrSoundRingHeader *h = &r->region->header;
    uint64_t epoch = atomic_load(&h->epoch);
    if ((epoch & 1) || atomic_load(&h->revoked)) return 0;
    bool running = atomic_load(&h->ioRunning);
    uint64_t started = whoprrr_mixer_uptime_ns();
    int64_t end = atomic_load_explicit(&h->writeEnd, memory_order_acquire);
    int64_t valid = atomic_load_explicit(&h->validStart, memory_order_acquire);
    double rate = (double)atomic_load(&h->sampleRate);
    uint32_t cycleFrames = atomic_load(&h->cycleFrames);
    if (cycleFrames && cycleFrames != r->driverFrames) update_target(r, cycleFrames);
    if (epoch != r->epoch) {
        if (r->epoch) atomic_fetch_add_explicit(&r->epochs, 1, memory_order_relaxed);
        r->epoch = epoch;
        r->positioned = false;
    }
    if (!cycleFrames || rate <= 0 || r->outputRate <= 0) return 0;

    const int64_t targetStart = end - r->target;
    if (!r->positioned) {
        // On first attach or restart, wait for the target instead of reading
        // partial cycles immediately and then chasing the writer.
        if (targetStart < valid || !running) return 0;
        reposition(r, targetStart);
    } else if (r->cursor < valid) {
        atomic_fetch_add_explicit(&r->overrun, frames, memory_order_relaxed);
        reposition(r, targetStart > valid ? targetStart : valid);
        return 0;
    }
    if (end <= valid) return 0;
    if (r->outputMoved) {
        r->outputMoved = false;
        if (r->cursor < targetStart - guardFrames) reposition(r, targetStart);
    }

    double fill = (double)(end - r->cursor) - r->phase;
    atomic_store_explicit(&r->fill, (uint32_t)clamp(fill, 0, WhoprrrSoundRingFrames), memory_order_relaxed);
    // The output timestamp's scalar is actual host ticks per frame divided by nominal.
    // Suppress the fill controller inside one frame to preserve exact unity at lock.
    double interval = frames / r->outputRate;
    r->smoothedFill += fmin(1, interval / 0.25) * (fill - r->smoothedFill);
    double error = 0;
    if (running && fabs(r->smoothedFill - r->target) > 1) {
        error = (r->smoothedFill - r->target) / r->target;
    }
    r->integral = clamp(r->integral + 0.0004 * interval * error, -0.01, 0.01);
    double trim = clamp(0.003 * error + r->integral, -0.015, 0.015);
    if (!isfinite(rateScalar) || rateScalar < 0.95 || rateScalar > 1.05) rateScalar = 1;
    double step = (rate / r->outputRate) * rateScalar * (1 + trim);
    bool unity = step == 1 && r->phase == 0;

    int64_t first = r->cursor - (unity ? 0 : history);
    int64_t loadedFirst = first > valid ? first : valid;
    int64_t limit = end - r->cursor - (unity || !running ? 0 : lookAhead);
    uint32_t count = 0;
    if (limit > 0) {
        double available = ceil((limit - r->phase) / step);
        count = (uint32_t)clamp(available, 0, frames);
    }
    if (running && count < frames) atomic_fetch_add_explicit(&r->underflow, frames - count, memory_order_relaxed);
    if (!count) return 0;

    int64_t last = r->cursor + (int64_t)(r->phase + (count - 1) * step) + (unity ? 0 : lookAhead);
    if ((running && last >= end) || last - first >= WhoprrrSoundRingFrames + taps) return 0;
    int64_t loadedLast = last < end ? last : end - 1;
    bool hasCall = false;
    for (int64_t i = first; i < loadedFirst; i++) r->samples[i - first] = (Frame){0};
    for (int64_t i = loadedFirst; i <= loadedLast; i++) {
        size_t slot = (size_t)i & (WhoprrrSoundRingFrames - 1);
        uint64_t main = atomic_load_explicit(&r->region->main[slot], memory_order_acquire);
        uint64_t callSample = atomic_load_explicit(&r->region->call[slot], memory_order_acquire);
        memcpy(&r->samples[i - first].l, &main, sizeof(main));
        memcpy(&r->samples[i - first].callL, &callSample, sizeof(callSample));
        hasCall |= callSample != 0;
    }
    for (int64_t i = loadedLast + 1; i <= last; i++) r->samples[i - first] = (Frame){0};
    int64_t publishedEnd = atomic_load_explicit(&h->writeEnd, memory_order_acquire);
    int64_t publishedStart = atomic_load_explicit(&h->validStart, memory_order_acquire);
    if (atomic_load(&h->revoked) || atomic_load(&h->epoch) != epoch) return 0;
    if (publishedStart > loadedFirst || publishedEnd - loadedFirst > WhoprrrSoundRingFrames) {
        atomic_fetch_add_explicit(&r->overrun, frames, memory_order_relaxed);
        int64_t next = publishedEnd - r->target;
        reposition(r, next > publishedStart ? next : publishedStart);
        return 0;
    }

    for (uint32_t i = 0; i < count; i++) {
        Frame sample = {0};
        if (unity) {
            sample = r->samples[i];
        } else {
            double position = r->phase + i * step;
            unsigned index = (unsigned)position;
            float phase = (float)((position - index) * phases);
            unsigned p = (unsigned)phase;
            // The float conversion can round to the endpoint.
            if (p == phases) p--;
            float weight = phase - p;
            const float *a = r->coefficients[p], *b = r->coefficients[p + 1];
            const Frame *source = r->samples + index;
            for (unsigned j = 0; j < taps; j++) {
                float c = a[j] + (b[j] - a[j]) * weight;
                sample.l += source[j].l * c;
                sample.r += source[j].r * c;
                if (hasCall) {
                    sample.callL += source[j].callL * c;
                    sample.callR += source[j].callR * c;
                }
            }
        }
        float fade = r->fadeLeft ? 1 - (float)r->fadeLeft-- / r->fadeFrames : 1;
        left[i] = sample.l * fade;
        right[i] = sample.r * fade;
        call[2 * i] = sample.callL * fade;
        call[2 * i + 1] = sample.callR * fade;
    }
    // Advance only by what was actually read; the unwritten suffix is silence.
    double advanced = r->phase + count * step;
    int64_t whole = (int64_t)advanced;
    r->cursor += whole;
    r->phase = advanced - whole;
    uint64_t elapsed = whoprrr_mixer_uptime_ns() - started;
    atomic_fetch_add_explicit(&r->callbacks, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&r->cpu, elapsed, memory_order_relaxed);
    record_max(&r->maxCPU, elapsed);
    return count;
}

bool whoprrr_sound_ring_can_play(const WhoprrrSoundRingReader *r) {
    const WhoprrrSoundRingHeader *h = &r->region->header;
    return !atomic_load(&h->revoked) && atomic_load(&h->epoch) == r->epoch;
}

WhoprrrSoundRingStats whoprrr_sound_ring_stats(WhoprrrSoundRingReader *r) {
    return (WhoprrrSoundRingStats){
        .underflowFrames = atomic_exchange_explicit(&r->underflow, 0, memory_order_relaxed),
        .overrunFrames = atomic_exchange_explicit(&r->overrun, 0, memory_order_relaxed),
        .epochChanges = atomic_exchange_explicit(&r->epochs, 0, memory_order_relaxed),
        .activeCallbacks = atomic_exchange_explicit(&r->callbacks, 0, memory_order_relaxed),
        .resamplerNS = atomic_exchange_explicit(&r->cpu, 0, memory_order_relaxed),
        .maxResamplerNS = atomic_exchange_explicit(&r->maxCPU, 0, memory_order_relaxed),
        .fillFrames = atomic_load_explicit(&r->fill, memory_order_relaxed),
    };
}
