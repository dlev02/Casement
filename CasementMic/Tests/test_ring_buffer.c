/*
 * test_ring_buffer.c
 *
 * Stress and correctness harness for CasementRingBuffer covering:
 *   1. Initial / stopped silence and write ignored while stopped.
 *   2. Two simultaneous readers reading a non-repeating waveform at different
 *      timeline offsets with zero unexpected silence in steady state.
 *   3. Wraparound across 12 full ring buffer cycles with non-repeating values.
 *   4. Forward/backward sample-time discontinuities, small forward gaps, and
 *      small backward overlaps.
 *   5. Writer stop, heartbeat starvation, and restart generation isolation.
 *   6. Lifecycle epoch isolation (stale writer cannot reactivate stopped or
 *      pollute restarted feed sessions).
 *   7. Overlapping backward rewrite consistency (rewriteVersion prevents
 *      mixed half-old / half-new blocks under concurrent readers).
 *   8. Drift, partial boundary overlaps, negative times, and INT64 safety.
 *   9. Concurrent multi-threaded writer + 3 readers (TSan-safe verification).
 *
 * Copyright (C) 2026 Casement Contributors
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

#include "../CasementRingBuffer.h"

#include <assert.h>
#include <limits.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/*
 * Non-repeating deterministic waveform keyed directly to (salt, sampleIndex).
 * Maps SplitMix64 output onto [-1.0, -0.05] U [0.05, 1.0] so valid samples are
 * never equal to 0.0f silence and never repeat across buffer wraparounds.
 */
static float synth_unique(uint64_t salt, int64_t sampleIndex) {
    uint64_t x = ((uint64_t)sampleIndex) ^ (salt * 0x9E3779B97F4A7C15ull);
    x = (x ^ (x >> 30)) * 0xBF58476D1CE4E5B9ull;
    x = (x ^ (x >> 27)) * 0x94D049BB133111EBull;
    x = x ^ (x >> 31);

    uint32_t magBits = (uint32_t)(x & 0x007FFFFFull); /* 23-bit mantissa precision */
    float mag = 0.05f + ((float)magBits / (float)0x00800000u) * 0.95f;
    return ((x >> 63) != 0ull) ? -mag : mag;
}

static bool all_zero(const float* buf, size_t count) {
    for (size_t i = 0; i < count; ++i) {
        if (buf[i] != 0.0f) {
            return false;
        }
    }
    return true;
}

static void assert_exact(float actual, float expected, const char* ctx, int64_t idx) {
    uint32_t a = 0u, e = 0u;
    memcpy(&a, &actual, sizeof(a));
    memcpy(&e, &expected, sizeof(e));
    if (a != e) {
        fprintf(stderr, "FAIL [%s] at sample %lld: got %.9f (0x%08x), expected %.9f (0x%08x)\n",
                ctx, (long long)idx, (double)actual, a, (double)expected, e);
        abort();
    }
}

static void test_initial_and_stopped_silence(void) {
    static CasementRingBuffer rb;
    casement_ring_buffer_init(&rb, 10000ull);

    float out[256];
    memset(out, 0x7F, sizeof(out));
    size_t got = casement_ring_buffer_read(&rb, 0, out, 256, 100ull);
    assert(got == 0u);
    assert(all_zero(out, 256));

    /* Writing while stopped must be ignored. */
    float in[256];
    for (size_t i = 0; i < 256; ++i) {
        in[i] = 0.5f;
    }
    casement_ring_buffer_write(&rb, 0, in, 256, 100ull);

    memset(out, 0x7F, sizeof(out));
    got = casement_ring_buffer_read(&rb, 0, out, 256, 100ull);
    assert(got == 0u);
    assert(all_zero(out, 256));

    printf("PASS: initial_and_stopped_silence\n");
}

static void test_two_readers_different_offsets(void) {
    static CasementRingBuffer rb;
    casement_ring_buffer_init(&rb, 0ull);
    uint64_t epoch = casement_ring_buffer_set_feed_running(&rb, true, 1ull);
    assert(epoch != 0ull);

    const size_t block = 256u;
    const size_t totalFrames = 8192u;
    float writeBuf[block];
    float readA[block];
    float readB[block];

    for (size_t base = 0u; base < totalFrames; base += block) {
        for (size_t i = 0u; i < block; ++i) {
            writeBuf[i] = synth_unique(1ull, (int64_t)(base + i));
        }
        casement_ring_buffer_write_with_epoch(&rb, epoch, (int64_t)base, writeBuf, block, 10ull + base);

        int64_t end = (int64_t)(base + block);
        int64_t posA = end - 512;
        int64_t posB = end - 2048;

        size_t gotA = casement_ring_buffer_read(&rb, posA, readA, block, 10ull + base);
        size_t gotB = casement_ring_buffer_read(&rb, posB, readB, block, 10ull + base);

        /* Once fully inside written range, assert zero unexpected silence. */
        if (posA >= 0) {
            assert(gotA == block);
        }
        if (posB >= 0) {
            assert(gotB == block);
        }

        for (size_t i = 0u; i < block; ++i) {
            int64_t sA = posA + (int64_t)i;
            assert_exact(readA[i], (sA >= 0) ? synth_unique(1ull, sA) : 0.0f, "readerA", sA);

            int64_t sB = posB + (int64_t)i;
            assert_exact(readB[i], (sB >= 0) ? synth_unique(1ull, sB) : 0.0f, "readerB", sB);
        }
    }

    /* Non-destructive: re-reading identical spans yields bit-exact matches. */
    float copy1[512];
    float copy2[512];
    assert(casement_ring_buffer_read(&rb, 4096, copy1, 512, 99999ull) == 512u);
    assert(casement_ring_buffer_read(&rb, 4096, copy2, 512, 99999ull) == 512u);
    assert(memcmp(copy1, copy2, sizeof(copy1)) == 0);

    printf("PASS: two_readers_different_offsets\n");
}

static void test_multiple_wraparound_cycles(void) {
    static CasementRingBuffer rb;
    casement_ring_buffer_init(&rb, 0ull);
    uint64_t epoch = casement_ring_buffer_set_feed_running(&rb, true, 1ull);

    const size_t block = 512u;
    const size_t cycles = 12u;
    const int64_t totalFrames = (int64_t)(cycles * CASEMENT_RING_CAPACITY);
    float writeBuf[block];
    float readBuf[block];

    for (int64_t base = 0; base < totalFrames; base += (int64_t)block) {
        for (size_t i = 0u; i < block; ++i) {
            writeBuf[i] = synth_unique(2ull, base + (int64_t)i);
        }
        casement_ring_buffer_write_with_epoch(&rb, epoch, base, writeBuf, block, (uint64_t)base + 1ull);

        if (base >= (int64_t)CASEMENT_RING_CAPACITY) {
            int64_t tailPos = base - 1024;
            size_t got = casement_ring_buffer_read(&rb, tailPos, readBuf, block, (uint64_t)base + 1ull);
            assert(got == block);
            for (size_t i = 0u; i < block; ++i) {
                assert_exact(readBuf[i], synth_unique(2ull, tailPos + (int64_t)i), "wrap_tail", tailPos + (int64_t)i);
            }

            /* Expired frame from > 1 full cycle ago must return silence. */
            int64_t stalePos = base - (int64_t)CASEMENT_RING_CAPACITY - 128;
            got = casement_ring_buffer_read(&rb, stalePos, readBuf, block, (uint64_t)base + 1ull);
            assert(got == 0u);
            assert(all_zero(readBuf, block));
        }
    }

    printf("PASS: multiple_wraparound_cycles\n");
}

static void test_discontinuities_gaps_and_overlaps(void) {
    static CasementRingBuffer rb;
    casement_ring_buffer_init(&rb, 0ull);
    uint64_t epoch = casement_ring_buffer_set_feed_running(&rb, true, 1ull);

    float w[1024];
    float r[1024];

    for (size_t i = 0u; i < 1024u; ++i) {
        w[i] = synth_unique(3ull, 1000 + (int64_t)i);
    }
    casement_ring_buffer_write_with_epoch(&rb, epoch, 1000, w, 1024u, 10ull);

    /* Small forward gap: [2500, 3524). Gap [2024, 2500) reads as silence. */
    for (size_t i = 0u; i < 1024u; ++i) {
        w[i] = synth_unique(3ull, 2500 + (int64_t)i);
    }
    casement_ring_buffer_write_with_epoch(&rb, epoch, 2500, w, 1024u, 20ull);

    size_t got = casement_ring_buffer_read(&rb, 1900, r, 700u, 20ull);
    assert(got == 224u);
    for (size_t i = 0u; i < 700u; ++i) {
        int64_t s = 1900 + (int64_t)i;
        float expected = (s < 2024 || s >= 2500) ? synth_unique(3ull, s) : 0.0f;
        assert_exact(r[i], expected, "small_gap", s);
    }

    /* Small backward overlap rewrite inside tolerance: [3400, 3656). */
    CasementRingBufferStatus before, after;
    assert(casement_ring_buffer_get_status(&rb, &before));

    float overlap[256];
    for (size_t i = 0u; i < 256u; ++i) {
        overlap[i] = synth_unique(4ull, 3400 + (int64_t)i);
    }
    casement_ring_buffer_write_with_epoch(&rb, epoch, 3400, overlap, 256u, 30ull);

    assert(casement_ring_buffer_get_status(&rb, &after));
    /* Must bump rewriteVersion twice (before and after slot writes). */
    assert(after.rewriteVersion == before.rewriteVersion + 2ull);

    got = casement_ring_buffer_read(&rb, 3300, r, 356u, 30ull);
    assert(got == 356u);
    for (size_t i = 0u; i < 100u; ++i) {
        assert_exact(r[i], synth_unique(3ull, 3300 + (int64_t)i), "overlap_before", 3300 + (int64_t)i);
    }
    for (size_t i = 100u; i < 356u; ++i) {
        assert_exact(r[i], synth_unique(4ull, 3300 + (int64_t)i), "overlap_new", 3300 + (int64_t)i);
    }

    /* Large forward jump (> ring capacity): old region vanishes. */
    for (size_t i = 0u; i < 1024u; ++i) {
        w[i] = synth_unique(5ull, 100000 + (int64_t)i);
    }
    casement_ring_buffer_write_with_epoch(&rb, epoch, 100000, w, 1024u, 40ull);
    assert(casement_ring_buffer_read(&rb, 2500, r, 512u, 40ull) == 0u);
    assert(all_zero(r, 512u));
    assert(casement_ring_buffer_read(&rb, 100000, r, 1024u, 40ull) == 1024u);
    for (size_t i = 0u; i < 1024u; ++i) {
        assert_exact(r[i], synth_unique(5ull, 100000 + (int64_t)i), "fwd_jump", 100000 + (int64_t)i);
    }

    /* Large backward jump: old region vanishes. */
    for (size_t i = 0u; i < 1024u; ++i) {
        w[i] = synth_unique(6ull, 500 + (int64_t)i);
    }
    casement_ring_buffer_write_with_epoch(&rb, epoch, 500, w, 1024u, 50ull);
    assert(casement_ring_buffer_read(&rb, 100000, r, 512u, 50ull) == 0u);
    assert(all_zero(r, 512u));
    assert(casement_ring_buffer_read(&rb, 500, r, 1024u, 50ull) == 1024u);
    for (size_t i = 0u; i < 1024u; ++i) {
        assert_exact(r[i], synth_unique(6ull, 500 + (int64_t)i), "back_jump", 500 + (int64_t)i);
    }

    /* Oversized single write keeps only trailing CASEMENT_RING_CAPACITY frames. */
    size_t bigCount = CASEMENT_RING_CAPACITY + 2048u;
    float* big = (float*)malloc(bigCount * sizeof(float));
    assert(big != NULL);
    for (size_t i = 0u; i < bigCount; ++i) {
        big[i] = synth_unique(7ull, 200000 + (int64_t)i);
    }
    casement_ring_buffer_write_with_epoch(&rb, epoch, 200000, big, bigCount, 60ull);
    assert(casement_ring_buffer_read(&rb, 200000, r, 512u, 60ull) == 0u);
    assert(all_zero(r, 512u));
    int64_t keptStart = 200000 + 2048;
    assert(casement_ring_buffer_read(&rb, keptStart, r, 512u, 60ull) == 512u);
    for (size_t i = 0u; i < 512u; ++i) {
        assert_exact(r[i], synth_unique(7ull, keptStart + (int64_t)i), "oversized_kept", keptStart + (int64_t)i);
    }
    free(big);

    printf("PASS: discontinuities_gaps_and_overlaps\n");
}

static void test_lifecycle_epoch_isolation(void) {
    static CasementRingBuffer rb;
    casement_ring_buffer_init(&rb, 0ull);

    uint64_t epoch1 = casement_ring_buffer_set_feed_running(&rb, true, 100ull);
    assert(epoch1 != 0ull);

    float w1[512], w2[512], r[512];
    for (size_t i = 0u; i < 512u; ++i) {
        w1[i] = synth_unique(10ull, 1000 + (int64_t)i);
        w2[i] = synth_unique(20ull, 1000 + (int64_t)i);
    }

    casement_ring_buffer_write_with_epoch(&rb, epoch1, 1000, w1, 512u, 100ull);
    assert(casement_ring_buffer_read(&rb, 1000, r, 512u, 100ull) == 512u);
    assert_exact(r[0], w1[0], "epoch1_ok", 1000);

    /* Stop feed: stale write under epoch1 MUST NOT reactivate or publish data. */
    assert(casement_ring_buffer_set_feed_running(&rb, false, 200ull) == 0ull);
    casement_ring_buffer_write_with_epoch(&rb, epoch1, 1000, w1, 512u, 200ull);
    assert(casement_ring_buffer_read(&rb, 1000, r, 512u, 200ull) == 0u);
    assert(all_zero(r, 512u));

    /* Restart feed under epoch2: stale write under epoch1 MUST NOT leak into epoch2. */
    uint64_t epoch2 = casement_ring_buffer_set_feed_running(&rb, true, 300ull);
    assert(epoch2 != 0ull && epoch2 != epoch1);
    casement_ring_buffer_write_with_epoch(&rb, epoch1, 1000, w1, 512u, 300ull);
    assert(casement_ring_buffer_read(&rb, 1000, r, 512u, 300ull) == 0u);
    assert(all_zero(r, 512u));

    /* Valid write under epoch2 succeeds cleanly. */
    casement_ring_buffer_write_with_epoch(&rb, epoch2, 1000, w2, 512u, 310ull);
    assert(casement_ring_buffer_read(&rb, 1000, r, 512u, 310ull) == 512u);
    for (size_t i = 0u; i < 512u; ++i) {
        assert_exact(r[i], w2[i], "epoch2_ok", 1000 + (int64_t)i);
    }

    printf("PASS: lifecycle_epoch_isolation\n");
}

static void test_stop_starvation_and_restart(void) {
    static CasementRingBuffer rb;
    const uint64_t staleTimeout = 1000ull;
    casement_ring_buffer_init(&rb, staleTimeout);
    uint64_t epoch1 = casement_ring_buffer_set_feed_running(&rb, true, 5000ull);

    float w[512];
    float r[512];
    for (size_t i = 0u; i < 512u; ++i) {
        w[i] = synth_unique(30ull, 10000 + (int64_t)i);
    }
    casement_ring_buffer_write_with_epoch(&rb, epoch1, 10000, w, 512u, 5000ull);

    assert(casement_ring_buffer_read(&rb, 10000, r, 512u, 5500ull) == 512u);
    assert_exact(r[0], w[0], "fresh", 10000);

    assert(casement_ring_buffer_read(&rb, 10000, r, 512u, 6000ull) == 512u);
    assert(casement_ring_buffer_read(&rb, 10000, r, 512u, 6001ull) == 0u);
    assert(all_zero(r, 512u));

    casement_ring_buffer_set_feed_running(&rb, false, 5010ull);
    assert(casement_ring_buffer_read(&rb, 10000, r, 512u, 5010ull) == 0u);
    assert(all_zero(r, 512u));

    uint64_t epoch2 = casement_ring_buffer_set_feed_running(&rb, true, 7000ull);
    assert(casement_ring_buffer_read(&rb, 10000, r, 512u, 7000ull) == 0u);
    assert(all_zero(r, 512u));

    for (size_t i = 0u; i < 512u; ++i) {
        w[i] = synth_unique(31ull, 10000 + (int64_t)i);
    }
    casement_ring_buffer_write_with_epoch(&rb, epoch2, 10000, w, 512u, 7000ull);
    assert(casement_ring_buffer_read(&rb, 10000, r, 512u, 7000ull) == 512u);
    assert_exact(r[0], w[0], "restarted", 10000);

    printf("PASS: stop_starvation_and_restart\n");
}

static void test_drift_partial_and_int64_boundaries(void) {
    static CasementRingBuffer rb;
    casement_ring_buffer_init(&rb, 0ull);
    uint64_t epoch = casement_ring_buffer_set_feed_running(&rb, true, 1ull);

    float w[512];
    float r[512];
    for (size_t i = 0u; i < 512u; ++i) {
        w[i] = synth_unique(40ull, -256 + (int64_t)i);
    }
    casement_ring_buffer_write_with_epoch(&rb, epoch, -256, w, 512u, 1ull);

    size_t got = casement_ring_buffer_read(&rb, -384, r, 256u, 2ull);
    assert(got == 128u);
    assert(all_zero(r, 128u));
    for (size_t i = 128u; i < 256u; ++i) {
        assert_exact(r[i], synth_unique(40ull, -384 + (int64_t)i), "partial_start", -384 + (int64_t)i);
    }

    got = casement_ring_buffer_read(&rb, 128, r, 256u, 2ull);
    assert(got == 128u);
    for (size_t i = 0u; i < 128u; ++i) {
        assert_exact(r[i], synth_unique(40ull, 128 + (int64_t)i), "partial_end", 128 + (int64_t)i);
    }
    assert(all_zero(r + 128u, 128u));

    assert(casement_ring_buffer_read(&rb, 999999, r, 512u, 2ull) == 0u);
    assert(all_zero(r, 512u));

    assert(casement_ring_buffer_read(&rb, INT64_MAX - 10, r, 64u, 2ull) == 0u);
    assert(all_zero(r, 64u));
    assert(casement_ring_buffer_read(&rb, INT64_MIN, r, 64u, 2ull) == 0u);
    assert(all_zero(r, 64u));

    casement_ring_buffer_write_with_epoch(&rb, epoch, INT64_MAX - 10, w, 64u, 2ull);
    assert(casement_ring_buffer_read(&rb, -256, r, 512u, 2ull) == 512u);

    printf("PASS: drift_partial_and_int64_boundaries\n");
}

/* ============================================================================
 * Concurrent Overlapping Backward Rewrite Consistency Test
 * ========================================================================= */

typedef struct RewriteStressContext {
    CasementRingBuffer*    rb;
    uint64_t               epoch;
    _Atomic bool           done;
    _Atomic uint_least64_t checkedBlocks;
    _Atomic uint_least64_t mixedBlocks;
} RewriteStressContext;

static void* rewrite_writer_thread(void* arg) {
    RewriteStressContext* ctx = (RewriteStressContext*)arg;
    float wave[1024];

    for (uint64_t iter = 1ull; iter <= 20000ull; ++iter) {
        for (size_t i = 0u; i < 1024u; ++i) {
            wave[i] = (float)iter;
        }
        casement_ring_buffer_write_with_epoch(ctx->rb, ctx->epoch, 0, wave, 1024u, iter);
    }

    atomic_store_explicit(&ctx->done, true, memory_order_release);
    return NULL;
}

static void* rewrite_reader_thread(void* arg) {
    RewriteStressContext* ctx = (RewriteStressContext*)arg;
    float out[512];
    uint64_t localChecked = 0ull;
    uint64_t localMixed = 0ull;

    while (!atomic_load_explicit(&ctx->done, memory_order_acquire)) {
        size_t got = casement_ring_buffer_read(ctx->rb, 256, out, 512u, 1000000ull);
        if (got == 0u) {
            continue;
        }
        if (got != 512u) {
            ++localMixed;
            continue;
        }
        float first = out[0];
        for (size_t i = 1u; i < 512u; ++i) {
            if (out[i] != first) {
                ++localMixed;
                break;
            }
        }
        ++localChecked;
    }

    atomic_fetch_add_explicit(&ctx->checkedBlocks, localChecked, memory_order_relaxed);
    atomic_fetch_add_explicit(&ctx->mixedBlocks, localMixed, memory_order_relaxed);
    return NULL;
}

static void test_concurrent_overlapping_backward_rewrites(void) {
    static CasementRingBuffer rb;
    casement_ring_buffer_init(&rb, 0ull);
    uint64_t epoch = casement_ring_buffer_set_feed_running(&rb, true, 1ull);

    /* Seed initial block so readers always see complete spans or silence. */
    float seed[1024];
    for (size_t i = 0u; i < 1024u; ++i) {
        seed[i] = 1.0f;
    }
    casement_ring_buffer_write_with_epoch(&rb, epoch, 0, seed, 1024u, 1ull);

    RewriteStressContext ctx;
    ctx.rb = &rb;
    ctx.epoch = epoch;
    atomic_init(&ctx.done, false);
    atomic_init(&ctx.checkedBlocks, 0ull);
    atomic_init(&ctx.mixedBlocks, 0ull);

    pthread_t writer, r1, r2;
    assert(pthread_create(&r1, NULL, rewrite_reader_thread, &ctx) == 0);
    assert(pthread_create(&r2, NULL, rewrite_reader_thread, &ctx) == 0);
    assert(pthread_create(&writer, NULL, rewrite_writer_thread, &ctx) == 0);

    pthread_join(writer, NULL);
    pthread_join(r1, NULL);
    pthread_join(r2, NULL);

    uint64_t checked = atomic_load(&ctx.checkedBlocks);
    uint64_t mixed = atomic_load(&ctx.mixedBlocks);
    assert(mixed == 0ull);
    assert(checked > 0ull);

    printf("PASS: concurrent_overlapping_backward_rewrites (checked_blocks=%llu, mixed=%llu)\n",
           (unsigned long long)checked,
           (unsigned long long)mixed);
}

/* ============================================================================
 * Multi-threaded Concurrent Forward Stress Test (TSan-clean)
 * ========================================================================= */

typedef struct StressContext {
    CasementRingBuffer*    rb;
    uint64_t               epoch;
    _Atomic bool           done;
    _Atomic int_least64_t  publishedEnd;
    _Atomic uint_least64_t totalCheckedFrames;
    _Atomic uint_least64_t totalMismatches;
} StressContext;

typedef struct ReaderArgs {
    StressContext* ctx;
    int64_t        lagFrames;
    size_t         blockSize;
} ReaderArgs;

static void* stress_writer_thread(void* arg) {
    StressContext* ctx = (StressContext*)arg;
    const size_t block = 256u;
    const size_t totalBlocks = 4000u; /* 1,024,000 frames ~= 31.25 full ring cycles */
    float buf[block];

    for (size_t b = 0u; b < totalBlocks; ++b) {
        int64_t start = (int64_t)(b * block);
        for (size_t i = 0u; i < block; ++i) {
            buf[i] = synth_unique(99ull, start + (int64_t)i);
        }
        casement_ring_buffer_write_with_epoch(ctx->rb, ctx->epoch, start, buf, block, (uint64_t)b + 1ull);
        atomic_store_explicit(&ctx->publishedEnd, start + (int64_t)block, memory_order_release);
    }

    atomic_store_explicit(&ctx->done, true, memory_order_release);
    return NULL;
}

static void* stress_reader_thread(void* arg) {
    ReaderArgs* args = (ReaderArgs*)arg;
    StressContext* ctx = args->ctx;
    float* buf = (float*)malloc(args->blockSize * sizeof(float));
    assert(buf != NULL);

    uint64_t localChecked = 0ull;
    uint64_t localMismatches = 0ull;

    while (!atomic_load_explicit(&ctx->done, memory_order_acquire)) {
        int64_t head = atomic_load_explicit(&ctx->publishedEnd, memory_order_acquire);
        if (head <= args->lagFrames + (int64_t)args->blockSize) {
            continue;
        }
        int64_t readStart = head - args->lagFrames;
        casement_ring_buffer_read(ctx->rb, readStart, buf, args->blockSize, 1000000ull);

        for (size_t i = 0u; i < args->blockSize; ++i) {
            float got = buf[i];
            if (got == 0.0f) {
                continue;
            }
            float expected = synth_unique(99ull, readStart + (int64_t)i);
            uint32_t ga = 0u, ea = 0u;
            memcpy(&ga, &got, sizeof(ga));
            memcpy(&ea, &expected, sizeof(ea));
            if (ga != ea) {
                ++localMismatches;
            }
            ++localChecked;
        }
    }

    atomic_fetch_add_explicit(&ctx->totalCheckedFrames, localChecked, memory_order_relaxed);
    atomic_fetch_add_explicit(&ctx->totalMismatches, localMismatches, memory_order_relaxed);
    free(buf);
    return NULL;
}

static void test_concurrent_writer_and_three_readers(void) {
    static CasementRingBuffer rb;
    casement_ring_buffer_init(&rb, 0ull);
    uint64_t epoch = casement_ring_buffer_set_feed_running(&rb, true, 1ull);

    StressContext ctx;
    ctx.rb = &rb;
    ctx.epoch = epoch;
    atomic_init(&ctx.done, false);
    atomic_init(&ctx.publishedEnd, 0);
    atomic_init(&ctx.totalCheckedFrames, 0ull);
    atomic_init(&ctx.totalMismatches, 0ull);

    ReaderArgs r1 = { &ctx, 512, 128u };
    ReaderArgs r2 = { &ctx, 4096, 256u };
    ReaderArgs r3 = { &ctx, (int64_t)CASEMENT_RING_CAPACITY - 128, 512u };

    pthread_t writer, t1, t2, t3;
    assert(pthread_create(&t1, NULL, stress_reader_thread, &r1) == 0);
    assert(pthread_create(&t2, NULL, stress_reader_thread, &r2) == 0);
    assert(pthread_create(&t3, NULL, stress_reader_thread, &r3) == 0);
    assert(pthread_create(&writer, NULL, stress_writer_thread, &ctx) == 0);

    pthread_join(writer, NULL);
    pthread_join(t1, NULL);
    pthread_join(t2, NULL);
    pthread_join(t3, NULL);

    uint64_t checked = atomic_load(&ctx.totalCheckedFrames);
    uint64_t mismatches = atomic_load(&ctx.totalMismatches);
    assert(mismatches == 0ull);
    assert(checked > 0ull);

    printf("PASS: concurrent_writer_and_three_readers (checked=%llu non-zero samples, mismatches=%llu)\n",
           (unsigned long long)checked,
           (unsigned long long)mismatches);
}

int main(void) {
    assert(atomic_is_lock_free(&((CasementRingBuffer*)0)->slots[0]));

    test_initial_and_stopped_silence();
    test_two_readers_different_offsets();
    test_multiple_wraparound_cycles();
    test_discontinuities_gaps_and_overlaps();
    test_lifecycle_epoch_isolation();
    test_stop_starvation_and_restart();
    test_drift_partial_and_int64_boundaries();
    test_concurrent_overlapping_backward_rewrites();
    test_concurrent_writer_and_three_readers();

    printf("ALL RING BUFFER TESTS PASSED\n");
    return 0;
}
