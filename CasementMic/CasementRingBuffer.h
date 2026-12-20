/*
 * CasementRingBuffer.h
 *
 * Lock-free, single-writer, multi-reader, timestamp-indexed circular buffer
 * for real-time mono Float32 audio.
 *
 * Key design properties:
 *   - Non-destructive reads: multiple concurrent consumers (e.g. Zoom, Discord,
 *     Skydive, T3 Code) read identical samples at independent timeline offsets
 *     without mutating any shared read cursor.
 *   - Separated lifecycle vs. write ownership:
 *       * lifecycleEpoch is written ONLY by StartIO/StopIO (0 = stopped,
 *         monotonic non-zero = active feed session).
 *       * writeMetaSeq and writer timeline fields are written ONLY by the
 *         single WriteMix writer.
 *     Readers require lifecycleEpoch != 0 AND writeEpoch == lifecycleEpoch,
 *     so a stale WriteMix from a stopped or previous session can never make
 *     a stopped/restarted feed appear active or restore old audio.
 *   - Per-slot packed 64-bit atomics:
 *     Each slot packs a 32-bit non-zero tag with 32-bit IEEE-754 sample bits
 *     in one _Atomic uint_least64_t so concurrent overwrites cannot produce
 *     torn samples. Within a fixed generation, folding the 49-bit wrap count
 *     into 32 bits distinguishes consecutive wraps for 2^32 wraps (~92.6 years
 *     at 48 kHz); across arbitrary discontinuity jumps, a 32-bit tag carries
 *     a theoretical 2^-32 collision chance, mitigated further by timeline
 *     window bounds, generation bumps, and rewriteVersion validation.
 *   - Overlapping backward rewrites bump rewriteVersion before and after the
 *     slot updates so readers reject any span that straddles a rewrite instead
 *     of returning a half-old / half-new block.
 *   - ARM64-safe seqlock ordering: odd sequence store followed by
 *     atomic_thread_fence(memory_order_release), payload stores, closing even
 *     release store; readers do acquire load, payload reads, acquire fence,
 *     and sequence re-check.
 *   - Wait-free bounded real-time paths: zero allocations, zero locks, zero
 *     logging or ObjC/Swift calls in write/read.
 *
 * Copyright (C) 2026 Casement Contributors
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

#ifndef CASEMENT_RING_BUFFER_H
#define CASEMENT_RING_BUFFER_H

#include "CasementMicConfig.h"

#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct CasementRingBuffer {
    /*
     * Packed atomic audio slots:
     *   bits 63..32: non-zero 32-bit tag (generation + folded wrap count)
     *   bits 31..0:  IEEE-754 float32 sample bits
     */
    _Atomic uint_least64_t slots[CASEMENT_RING_CAPACITY];

    /*
     * Feed lifecycle state — OWNED EXCLUSIVELY by StartIO/StopIO (under
     * driver stateMutex). Value 0 means stopped; non-zero values identify the
     * active feed session epoch. Never written by WriteMix.
     */
    _Atomic uint_least64_t lifecycleEpoch;
    _Atomic uint_least64_t nextLifecycleEpoch;

    /*
     * Writer metadata seqlock (even = stable, odd = writer updating) — OWNED
     * EXCLUSIVELY by the single WriteMix writer. Never written by StartIO or
     * StopIO.
     */
    _Atomic uint_least64_t writeMetaSeq;

    /*
     * Writer metadata fields (atomic so intermediate loads during a concurrent
     * writer update remain free of C11 data races under TSan).
     */
    _Atomic uint_least64_t writeEpoch;
    _Atomic uint_least32_t hasWritten;
    _Atomic uint_least32_t generation;
    _Atomic uint_least64_t rewriteVersion;
    _Atomic int_least64_t  originSampleTime;
    _Atomic int_least64_t  latestEndSampleTime;
    _Atomic uint_least64_t lastWriteHostTime;

    /* Immutable after initialization (0 disables host-time staleness check). */
    uint64_t maxStaleHostTicks;
} CasementRingBuffer;

typedef struct CasementRingBufferStatus {
    uint64_t lifecycleEpoch;
    uint64_t writeEpoch;
    bool     running;
    bool     hasWritten;
    uint32_t generation;
    uint64_t rewriteVersion;
    int64_t  originSampleTime;
    int64_t  latestEndSampleTime;
    uint64_t lastWriteHostTime;
} CasementRingBufferStatus;

/*
 * Initializes the ring buffer in the stopped, silent state.
 * maxStaleHostTicks specifies the maximum allowed elapsed host ticks between
 * writes before readers emit silence (pass 0 to disable heartbeat expiry).
 */
void casement_ring_buffer_init(CasementRingBuffer* rb, uint64_t maxStaleHostTicks);

/*
 * Marks the feed writer as running or stopped (lifecycle owner only).
 * Returns the new active lifecycleEpoch (non-zero when running, 0 when stopped).
 * Does NOT touch writer metadata or audio slots.
 */
uint64_t casement_ring_buffer_set_feed_running(CasementRingBuffer* rb,
                                               bool                running,
                                               uint64_t            hostTime);

/*
 * Writes frameCount mono Float32 samples starting at startSampleTime under an
 * explicit feed lifecycle epoch. If expectedEpoch == 0 or no longer matches
 * the current lifecycleEpoch, the write is ignored immediately.
 */
void casement_ring_buffer_write_with_epoch(CasementRingBuffer* rb,
                                           uint64_t            expectedEpoch,
                                           int64_t             startSampleTime,
                                           const float*        samples,
                                           size_t              frameCount,
                                           uint64_t            hostTime);

/*
 * Convenience wrapper that snapshots the current lifecycleEpoch and delegates
 * to casement_ring_buffer_write_with_epoch.
 */
void casement_ring_buffer_write(CasementRingBuffer* rb,
                                int64_t             startSampleTime,
                                const float*        samples,
                                size_t              frameCount,
                                uint64_t            hostTime);

/*
 * Reads frameCount mono Float32 samples starting at readStartSampleTime into
 * outSamples without advancing any shared cursor. Missing, expired, stopped,
 * stale-epoch, or rewrite-straddling frames are filled with 0.0f silence.
 *
 * Returns the number of frames copied from valid ring slots (the remaining
 * frames in outSamples are guaranteed to be 0.0f).
 */
size_t casement_ring_buffer_read(const CasementRingBuffer* rb,
                                 int64_t                   readStartSampleTime,
                                 float*                    outSamples,
                                 size_t                    frameCount,
                                 uint64_t                  hostTime);

/*
 * Captures a consistent snapshot of lifecycle and writer metadata.
 * Returns false if the writer metadata snapshot did not stabilize within the
 * bounded retry budget.
 */
bool casement_ring_buffer_get_status(const CasementRingBuffer* rb,
                                     CasementRingBufferStatus* outStatus);

#ifdef __cplusplus
}
#endif

#endif /* CASEMENT_RING_BUFFER_H */
