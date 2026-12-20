/*
 * CasementRingBuffer.c
 *
 * Implementation of the lock-free, timestamp-indexed multi-reader ring buffer.
 *
 * Copyright (C) 2026 Casement Contributors
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

#include "CasementRingBuffer.h"

#include <limits.h>
#include <string.h>

/* Bounded retry count so real-time readers remain strictly wait-free. */
#define CASEMENT_META_READ_MAX_RETRIES 8u

/*
 * Allow small backward rewrites (for minor host drift corrections) without
 * treating them as a full timeline discontinuity. Overlapping backward
 * rewrites bump rewriteVersion before and after writing slots so readers
 * never observe a half-old / half-new block.
 */
#define CASEMENT_BACKWARD_OVERLAP_TOLERANCE ((int64_t)(CASEMENT_RING_CAPACITY / 4u))

static inline uint32_t casement_next_generation(uint32_t current) {
    uint32_t next = current + 1u;
    return (next == 0u) ? 1u : next;
}

static inline uint64_t casement_next_epoch(uint64_t current) {
    uint64_t next = current + 1ull;
    return (next == 0ull) ? 1ull : next;
}

static inline uint32_t casement_slot_tag(uint32_t generation, int64_t sampleTime) {
    /*
     * Fold the 49-bit wrap index into 32 bits and mix with generation.
     * Consecutive wraps in the same generation differ for 2^32 wraps (~92.6
     * years at 48 kHz); across arbitrary discontinuity jumps, a 32-bit tag
     * carries a theoretical 2^-32 collision probability, further mitigated by
     * timeline window bounds, generation bumps, and rewriteVersion checks.
     */
    uint64_t wrap = ((uint64_t)sampleTime) >> CASEMENT_RING_CAPACITY_LOG2;
    uint32_t tag = (generation * 0x9E3779B1u) ^ (uint32_t)(wrap ^ (wrap >> 32));
    return (tag == 0u) ? 1u : tag;
}

static inline uint64_t casement_pack_slot(uint32_t tag, float sample) {
    uint32_t bits = 0u;
    memcpy(&bits, &sample, sizeof(bits));
    return (((uint64_t)tag) << 32) | (uint64_t)bits;
}

static inline bool casement_unpack_slot(uint64_t packed,
                                        uint32_t expectedTag,
                                        float*   outSample) {
    uint32_t actualTag = (uint32_t)(packed >> 32);
    if (actualTag != expectedTag) {
        return false;
    }
    uint32_t bits = (uint32_t)(packed & 0xFFFFFFFFull);
    memcpy(outSample, &bits, sizeof(bits));
    return true;
}

static inline uint64_t casement_seqlock_begin(CasementRingBuffer* rb) {
    uint64_t seq = atomic_load_explicit(&rb->writeMetaSeq, memory_order_relaxed);
    atomic_store_explicit(&rb->writeMetaSeq, seq + 1ull, memory_order_relaxed);
    /*
     * ARM64 requires an explicit release fence AFTER the odd sequence store
     * (before relaxed payload stores); stlr alone only orders prior accesses.
     */
    atomic_thread_fence(memory_order_release);
    return seq;
}

static inline void casement_seqlock_end(CasementRingBuffer* rb, uint64_t baseSeq) {
    /* Release store publishes all preceding payload stores to acquire readers. */
    atomic_store_explicit(&rb->writeMetaSeq, baseSeq + 2ull, memory_order_release);
}

static inline bool casement_read_write_meta_snapshot(const CasementRingBuffer* rb,
                                                     CasementRingBufferStatus* outStatus) {
    for (unsigned int attempt = 0; attempt < CASEMENT_META_READ_MAX_RETRIES; ++attempt) {
        uint64_t seq1 = atomic_load_explicit(&rb->writeMetaSeq, memory_order_acquire);
        if ((seq1 & 1ull) != 0ull) {
            continue;
        }

        uint64_t writeEpoch = atomic_load_explicit(&rb->writeEpoch, memory_order_relaxed);
        uint32_t hasWritten = atomic_load_explicit(&rb->hasWritten, memory_order_relaxed);
        uint32_t generation = atomic_load_explicit(&rb->generation, memory_order_relaxed);
        uint64_t rewriteVersion = atomic_load_explicit(&rb->rewriteVersion, memory_order_relaxed);
        int64_t origin = atomic_load_explicit(&rb->originSampleTime, memory_order_relaxed);
        int64_t latestEnd = atomic_load_explicit(&rb->latestEndSampleTime, memory_order_relaxed);
        uint64_t lastHost = atomic_load_explicit(&rb->lastWriteHostTime, memory_order_relaxed);

        atomic_thread_fence(memory_order_acquire);
        uint64_t seq2 = atomic_load_explicit(&rb->writeMetaSeq, memory_order_relaxed);
        if (seq1 == seq2) {
            outStatus->writeEpoch = writeEpoch;
            outStatus->hasWritten = (hasWritten != 0u);
            outStatus->generation = generation;
            outStatus->rewriteVersion = rewriteVersion;
            outStatus->originSampleTime = origin;
            outStatus->latestEndSampleTime = latestEnd;
            outStatus->lastWriteHostTime = lastHost;
            return true;
        }
    }

    return false;
}

static inline bool casement_would_overflow_add_i64(int64_t base, size_t count) {
    if (count > (size_t)INT64_MAX) {
        return true;
    }
    return base > (INT64_MAX - (int64_t)count);
}

void casement_ring_buffer_init(CasementRingBuffer* rb, uint64_t maxStaleHostTicks) {
    if (rb == NULL) {
        return;
    }

    for (size_t i = 0; i < CASEMENT_RING_CAPACITY; ++i) {
        atomic_init(&rb->slots[i], 0ull);
    }

    atomic_init(&rb->lifecycleEpoch, 0ull);
    atomic_init(&rb->nextLifecycleEpoch, 0ull);

    atomic_init(&rb->writeMetaSeq, 0ull);
    atomic_init(&rb->writeEpoch, 0ull);
    atomic_init(&rb->hasWritten, 0u);
    atomic_init(&rb->generation, 1u);
    atomic_init(&rb->rewriteVersion, 0ull);
    atomic_init(&rb->originSampleTime, 0);
    atomic_init(&rb->latestEndSampleTime, 0);
    atomic_init(&rb->lastWriteHostTime, 0ull);
    rb->maxStaleHostTicks = maxStaleHostTicks;
}

uint64_t casement_ring_buffer_set_feed_running(CasementRingBuffer* rb,
                                               bool                running,
                                               uint64_t            hostTime) {
    (void)hostTime;
    if (rb == NULL) {
        return 0ull;
    }

    /*
     * Owned exclusively by StartIO/StopIO (under stateMutex). Never modifies
     * writeMetaSeq or writer-owned fields, preserving strict single-writer
     * ownership for WriteMix.
     */
    if (!running) {
        atomic_store_explicit(&rb->lifecycleEpoch, 0ull, memory_order_release);
        return 0ull;
    }

    uint64_t prev = atomic_load_explicit(&rb->nextLifecycleEpoch, memory_order_relaxed);
    uint64_t epoch = casement_next_epoch(prev);
    atomic_store_explicit(&rb->nextLifecycleEpoch, epoch, memory_order_relaxed);
    atomic_store_explicit(&rb->lifecycleEpoch, epoch, memory_order_release);
    return epoch;
}

void casement_ring_buffer_write_with_epoch(CasementRingBuffer* rb,
                                           uint64_t            expectedEpoch,
                                           int64_t             startSampleTime,
                                           const float*        samples,
                                           size_t              frameCount,
                                           uint64_t            hostTime) {
    if (rb == NULL || samples == NULL || frameCount == 0u || expectedEpoch == 0ull) {
        return;
    }
    if (casement_would_overflow_add_i64(startSampleTime, frameCount)) {
        return;
    }

    /* Ignore stale or stopped writers immediately. */
    if (atomic_load_explicit(&rb->lifecycleEpoch, memory_order_acquire) != expectedEpoch) {
        return;
    }

    uint64_t prevEpoch = atomic_load_explicit(&rb->writeEpoch, memory_order_relaxed);
    uint32_t hasWritten = atomic_load_explicit(&rb->hasWritten, memory_order_relaxed);
    uint32_t generation = atomic_load_explicit(&rb->generation, memory_order_relaxed);
    uint64_t rewriteVersion = atomic_load_explicit(&rb->rewriteVersion, memory_order_relaxed);
    int64_t origin = atomic_load_explicit(&rb->originSampleTime, memory_order_relaxed);
    int64_t latestEnd = atomic_load_explicit(&rb->latestEndSampleTime, memory_order_relaxed);

    bool newSession = (prevEpoch != expectedEpoch);
    bool discontinuity = newSession;
    bool overlappingRewrite = false;

    if (newSession || hasWritten == 0u) {
        if (newSession) {
            generation = casement_next_generation(generation);
            /* Keep rewriteVersion even when idle while still advancing across sessions. */
            rewriteVersion = (rewriteVersion + 2ull) & ~1ull;
        }
        origin = startSampleTime;
        latestEnd = startSampleTime;
    } else {
        bool backwardJump = false;
        if (startSampleTime < origin) {
            backwardJump = true;
        } else if (startSampleTime < latestEnd) {
            uint64_t deltaBack = (uint64_t)latestEnd - (uint64_t)startSampleTime;
            if (deltaBack > (uint64_t)CASEMENT_BACKWARD_OVERLAP_TOLERANCE) {
                backwardJump = true;
            } else {
                overlappingRewrite = true;
            }
        }

        bool forwardJump = false;
        if (startSampleTime > latestEnd) {
            uint64_t deltaForward = (uint64_t)startSampleTime - (uint64_t)latestEnd;
            if (deltaForward > (uint64_t)CASEMENT_RING_CAPACITY) {
                forwardJump = true;
            }
        }

        if (backwardJump || forwardJump) {
            discontinuity = true;
            overlappingRewrite = false;
            generation = casement_next_generation(generation);
            /* Keep rewriteVersion even when idle while still advancing across discontinuities. */
            rewriteVersion = (rewriteVersion + 2ull) & ~1ull;
            origin = startSampleTime;
            latestEnd = startSampleTime;
        }
    }

    /*
     * If a single write exceeds the ring capacity, only keep the trailing
     * CASEMENT_RING_CAPACITY frames so we never overwrite newer samples with
     * older ones from the same call.
     */
    size_t writeOffset = 0u;
    size_t writeCount = frameCount;
    if (writeCount > CASEMENT_RING_CAPACITY) {
        writeOffset = frameCount - CASEMENT_RING_CAPACITY;
        writeCount = CASEMENT_RING_CAPACITY;
    }

    int64_t writeStart = startSampleTime + (int64_t)writeOffset;
    int64_t writeEnd = writeStart + (int64_t)writeCount;

    if (discontinuity) {
        /*
         * Invalidate the old timeline window before writing new-generation
         * slots so readers cannot observe a mix of old and new sessions.
         */
        uint64_t seq = casement_seqlock_begin(rb);
        atomic_store_explicit(&rb->writeEpoch, expectedEpoch, memory_order_relaxed);
        atomic_store_explicit(&rb->generation, generation, memory_order_relaxed);
        atomic_store_explicit(&rb->rewriteVersion, rewriteVersion, memory_order_relaxed);
        atomic_store_explicit(&rb->hasWritten, 0u, memory_order_relaxed);
        atomic_store_explicit(&rb->originSampleTime, writeStart, memory_order_relaxed);
        atomic_store_explicit(&rb->latestEndSampleTime, writeStart, memory_order_relaxed);
        casement_seqlock_end(rb, seq);

        origin = writeStart;
        latestEnd = writeStart;
    } else if (overlappingRewrite) {
        /*
         * Mark rewriteVersion ODD while overwriting existing slots so readers
         * arriving mid-rewrite immediately emit silence, and readers that
         * started before this write detect the change on exit.
         */
        rewriteVersion = (rewriteVersion | 1ull);
        uint64_t seq = casement_seqlock_begin(rb);
        atomic_store_explicit(&rb->rewriteVersion, rewriteVersion, memory_order_relaxed);
        casement_seqlock_end(rb, seq);
    }

    for (size_t i = 0; i < writeCount; ++i) {
        int64_t frameTime = writeStart + (int64_t)i;
        size_t slotIndex = (size_t)(((uint64_t)frameTime) & CASEMENT_RING_MASK);
        uint32_t tag = casement_slot_tag(generation, frameTime);
        uint64_t packed = casement_pack_slot(tag, samples[writeOffset + i]);
        atomic_store_explicit(&rb->slots[slotIndex], packed, memory_order_relaxed);
    }

    /*
     * Advance rewriteVersion to the next EVEN number on completion so readers
     * accept the newly written span only after every slot store is complete.
     */
    if (overlappingRewrite) {
        ++rewriteVersion;
    }

    int64_t newLatestEnd = (writeEnd > latestEnd) ? writeEnd : latestEnd;
    int64_t newOrigin = origin;
    if (writeStart < newOrigin) {
        newOrigin = writeStart;
    }
    /* Keep origin within the ring horizon of newLatestEnd without signed overflow. */
    if (newLatestEnd > (INT64_MIN + (int64_t)CASEMENT_RING_CAPACITY)) {
        int64_t minValid = newLatestEnd - (int64_t)CASEMENT_RING_CAPACITY;
        if (minValid > newOrigin) {
            newOrigin = minValid;
        }
    }

    /*
     * Re-check lifecycleEpoch immediately before publishing so a stale writer
     * that raced with StopIO/StartIO cannot publish under an obsolete epoch.
     * Even if StopIO occurs right after this check, readers still require
     * status.writeEpoch == lifecycleEpoch.
     */
    if (atomic_load_explicit(&rb->lifecycleEpoch, memory_order_acquire) != expectedEpoch) {
        return;
    }

    uint64_t seq = casement_seqlock_begin(rb);
    atomic_store_explicit(&rb->writeEpoch, expectedEpoch, memory_order_relaxed);
    atomic_store_explicit(&rb->generation, generation, memory_order_relaxed);
    atomic_store_explicit(&rb->rewriteVersion, rewriteVersion, memory_order_relaxed);
    atomic_store_explicit(&rb->hasWritten, 1u, memory_order_relaxed);
    atomic_store_explicit(&rb->originSampleTime, newOrigin, memory_order_relaxed);
    atomic_store_explicit(&rb->latestEndSampleTime, newLatestEnd, memory_order_relaxed);
    atomic_store_explicit(&rb->lastWriteHostTime, hostTime, memory_order_relaxed);
    casement_seqlock_end(rb, seq);
}

void casement_ring_buffer_write(CasementRingBuffer* rb,
                                int64_t             startSampleTime,
                                const float*        samples,
                                size_t              frameCount,
                                uint64_t            hostTime) {
    if (rb == NULL) {
        return;
    }
    uint64_t epoch = atomic_load_explicit(&rb->lifecycleEpoch, memory_order_acquire);
    if (epoch == 0ull) {
        return;
    }
    casement_ring_buffer_write_with_epoch(rb, epoch, startSampleTime, samples, frameCount, hostTime);
}

size_t casement_ring_buffer_read(const CasementRingBuffer* rb,
                                 int64_t                   readStartSampleTime,
                                 float*                    outSamples,
                                 size_t                    frameCount,
                                 uint64_t                  hostTime) {
    if (outSamples == NULL || frameCount == 0u) {
        return 0u;
    }

    if (rb == NULL) {
        memset(outSamples, 0, frameCount * sizeof(float));
        return 0u;
    }

    uint64_t activeEpoch = atomic_load_explicit(&rb->lifecycleEpoch, memory_order_acquire);
    if (activeEpoch == 0ull) {
        memset(outSamples, 0, frameCount * sizeof(float));
        return 0u;
    }

    CasementRingBufferStatus status;
    status.lifecycleEpoch = activeEpoch;
    if (!casement_read_write_meta_snapshot(rb, &status)) {
        memset(outSamples, 0, frameCount * sizeof(float));
        return 0u;
    }

    if (!status.hasWritten ||
        status.writeEpoch != activeEpoch ||
        (status.rewriteVersion & 1ull) != 0ull ||
        status.latestEndSampleTime <= status.originSampleTime) {
        memset(outSamples, 0, frameCount * sizeof(float));
        return 0u;
    }

    if (rb->maxStaleHostTicks > 0ull &&
        hostTime > status.lastWriteHostTime &&
        (hostTime - status.lastWriteHostTime) > rb->maxStaleHostTicks) {
        memset(outSamples, 0, frameCount * sizeof(float));
        return 0u;
    }

    /* Compute the effective valid window [windowStart, windowEnd). */
    int64_t windowEnd = status.latestEndSampleTime;
    int64_t windowStart = status.originSampleTime;
    if (windowEnd > (INT64_MIN + (int64_t)CASEMENT_RING_CAPACITY)) {
        int64_t ringFloor = windowEnd - (int64_t)CASEMENT_RING_CAPACITY;
        if (ringFloor > windowStart) {
            windowStart = ringFloor;
        }
    }

    size_t validFrames = 0u;
    uint32_t generation = status.generation;
    uint64_t rewriteVersion = status.rewriteVersion;

    for (size_t i = 0; i < frameCount; ++i) {
        if (casement_would_overflow_add_i64(readStartSampleTime, i)) {
            outSamples[i] = 0.0f;
            continue;
        }

        int64_t frameTime = readStartSampleTime + (int64_t)i;
        if (frameTime < windowStart || frameTime >= windowEnd) {
            outSamples[i] = 0.0f;
            continue;
        }

        size_t slotIndex = (size_t)(((uint64_t)frameTime) & CASEMENT_RING_MASK);
        uint32_t expectedTag = casement_slot_tag(generation, frameTime);
        uint64_t packed = atomic_load_explicit(&rb->slots[slotIndex], memory_order_relaxed);

        float sample = 0.0f;
        if (casement_unpack_slot(packed, expectedTag, &sample)) {
            outSamples[i] = sample;
            ++validFrames;
        } else {
            outSamples[i] = 0.0f;
        }
    }

    /*
     * Reject the block if the feed stopped, restarted under a new epoch,
     * hit a discontinuity, or overlapped a backward rewrite while reading.
     */
    uint64_t activeEpochAfter = atomic_load_explicit(&rb->lifecycleEpoch, memory_order_acquire);
    if (activeEpochAfter != activeEpoch) {
        memset(outSamples, 0, frameCount * sizeof(float));
        return 0u;
    }

    CasementRingBufferStatus after;
    if (!casement_read_write_meta_snapshot(rb, &after) ||
        after.writeEpoch != activeEpoch ||
        after.generation != generation ||
        after.rewriteVersion != rewriteVersion) {
        memset(outSamples, 0, frameCount * sizeof(float));
        return 0u;
    }

    return validFrames;
}

bool casement_ring_buffer_get_status(const CasementRingBuffer* rb,
                                     CasementRingBufferStatus* outStatus) {
    if (rb == NULL || outStatus == NULL) {
        return false;
    }
    uint64_t epoch = atomic_load_explicit(&rb->lifecycleEpoch, memory_order_acquire);
    if (!casement_read_write_meta_snapshot(rb, outStatus)) {
        return false;
    }
    outStatus->lifecycleEpoch = epoch;
    outStatus->running = (epoch != 0ull);
    return true;
}
