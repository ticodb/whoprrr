// Only clients requested by the control plane enter this bus. Per-client rings let
// ProcessOutput callbacks publish without contending on a shared mix or taking a lock.
enum { kSoundCallClients = 16, kSoundCallDrop = 255 };
static pid_t gSoundCallPIDs[kSoundClientCount];
static size_t gSoundCallPIDCount;
static UInt32 gCallGeneration;
static struct {
    _Atomic UInt64 owner;
    _Atomic UInt64 tags[kRingFrames];
    _Atomic UInt64 stereo[kRingFrames];
} gSoundCalls[kSoundCallClients];

static UInt64 CallTag(UInt64 sampleTime, UInt64 owner) {
    return ((owner & UINT16_MAX) << 48) | (sampleTime & UINT64_C(0x0000ffffffffffff));
}

static Boolean IsSoundCallPID(pid_t pid) {
    for (size_t i = 0; i < gSoundCallPIDCount; i++) if (gSoundCallPIDs[i] == pid) return true;
    return false;
}

static void ReleaseSoundCall(UInt32 id) {
    for (size_t i = 0; i < kSoundCallClients; i++) {
        UInt64 owner = atomic_load_explicit(&gSoundCalls[i].owner, memory_order_relaxed);
        if ((UInt32)(owner >> 32) == id) atomic_store_explicit(&gSoundCalls[i].owner, 0, memory_order_release);
    }
}

// Called under the control lock. An active call whose bus has no free slots stays silent.
static UInt32 AssignSoundCall(UInt32 id, pid_t pid) {
    if (!IsSoundCallPID(pid)) {
        ReleaseSoundCall(id);
        return 0;
    }
    size_t freeSlot = kSoundCallClients;
    for (size_t i = 0; i < kSoundCallClients; i++) {
        UInt64 owner = atomic_load_explicit(&gSoundCalls[i].owner, memory_order_relaxed);
        if ((UInt32)(owner >> 32) == id) return (UInt32)(i + 1);
        if (!owner && freeSlot == kSoundCallClients) freeSlot = i;
    }
    if (freeSlot == kSoundCallClients) return kSoundCallDrop;
    if (!(++gCallGeneration & UINT16_MAX)) gCallGeneration++;
    UInt64 owner = ((UInt64)id << 32) | gCallGeneration;
    atomic_store_explicit(&gSoundCalls[freeSlot].owner, owner, memory_order_release);
    return (UInt32)(freeSlot + 1);
}

static void SendSoundCall(UInt32 id, UInt32 route, Float32* buffer, UInt32 frames, UInt64 sampleTime) {
    if (route != kSoundCallDrop) {
        size_t slot = route - 1;
        UInt64 owner = atomic_load_explicit(&gSoundCalls[slot].owner, memory_order_acquire);
        if ((UInt32)(owner >> 32) == id) {
            for (UInt32 i = 0; i < frames; i++) {
                UInt32 index = (UInt32)((sampleTime + i) & (kRingFrames - 1));
                UInt64 stereo;
                memcpy(&stereo, buffer + i * kChannels, sizeof(stereo));
                atomic_store_explicit(&gSoundCalls[slot].tags[index], 0, memory_order_seq_cst);
                atomic_store_explicit(&gSoundCalls[slot].stereo[index], stereo, memory_order_seq_cst);
                atomic_store_explicit(&gSoundCalls[slot].tags[index], CallTag(sampleTime + i, owner), memory_order_seq_cst);
            }
        }
    }
    memset(buffer, 0, (size_t)frames * kChannels * sizeof(Float32));
}

static bool ReadSoundCalls(Float32* buffer, UInt32 frames, UInt64 sampleTime) {
    memset(buffer, 0, (size_t)frames * kChannels * sizeof(Float32));
    bool active = false;
    for (size_t slot = 0; slot < kSoundCallClients; slot++) {
        UInt64 owner = atomic_load_explicit(&gSoundCalls[slot].owner, memory_order_acquire);
        if (!owner) continue;
        active = true;
        for (UInt32 i = 0; i < frames; i++) {
            UInt32 index = (UInt32)((sampleTime + i) & (kRingFrames - 1));
            UInt64 expected = CallTag(sampleTime + i, owner);
            if (atomic_load_explicit(&gSoundCalls[slot].tags[index], memory_order_seq_cst) != expected) continue;
            UInt64 stereo = atomic_load_explicit(&gSoundCalls[slot].stereo[index], memory_order_seq_cst);
            if (atomic_load_explicit(&gSoundCalls[slot].tags[index], memory_order_seq_cst) != expected) continue;
            Float32 samples[kChannels];
            memcpy(samples, &stereo, sizeof(stereo));
            buffer[i * kChannels] += samples[0];
            buffer[i * kChannels + 1] += samples[1];
        }
    }
    return active;
}

static void ResetSoundCalls(void) {
    for (size_t slot = 0; slot < kSoundCallClients; slot++) {
        if (!atomic_load_explicit(&gSoundCalls[slot].owner, memory_order_relaxed)) continue;
        for (size_t i = 0; i < kRingFrames; i++) {
            atomic_store_explicit(&gSoundCalls[slot].tags[i], 0, memory_order_relaxed);
        }
    }
}
