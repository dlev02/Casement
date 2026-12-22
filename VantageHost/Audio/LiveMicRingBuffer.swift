import Synchronization

/// Strict single-producer / single-consumer circular buffer for mono Float32 samples between
/// `write()` (sole writer of `writeIndex`) and the CoreAudio IOProc thread (sole writer of
/// `readIndex`). Zero allocations, zero locks, zero logging in `render`.
nonisolated final class LiveMicRingBuffer: @unchecked Sendable {
    private let capacity: Int
    private let maxBufferedFrames: Int
    private let staleTimeoutNanos: UInt64
    private let storage: UnsafeMutablePointer<Float>
    struct Stats: Sendable {
        var framesWritten: UInt64
        var droppedFrames: UInt64
        var ioCallbacks: UInt64
        var underruns: UInt64
    }

    private let readIndex = Atomic<Int>(0)
    private let writeIndex = Atomic<Int>(0)
    private let active = Atomic<Bool>(false)
    private let lastWriteNanos = Atomic<UInt64>(0)
    private let framesWritten = Atomic<UInt64>(0)
    private let droppedFrames = Atomic<UInt64>(0)
    private let ioCallbacks = Atomic<UInt64>(0)
    private let underruns = Atomic<UInt64>(0)

    init(capacity: Int, maxBufferedFrames: Int, staleTimeoutNanos: UInt64) {
        self.capacity = capacity
        self.maxBufferedFrames = min(maxBufferedFrames, capacity - 1)
        self.staleTimeoutNanos = staleTimeoutNanos
        self.storage = .allocate(capacity: capacity)
        self.storage.initialize(repeating: 0, count: capacity)
    }

    deinit {
        storage.deinitialize(count: capacity)
        storage.deallocate()
    }

    func setActive(_ isActive: Bool) {
        active.store(isActive, ordering: .releasing)
    }

    /// Only call while the IOProc is stopped (before `AudioDeviceStart` or after `AudioDeviceStop`).
    func reset() {
        writeIndex.store(0, ordering: .releasing)
        readIndex.store(0, ordering: .releasing)
        lastWriteNanos.store(0, ordering: .releasing)
        framesWritten.store(0, ordering: .releasing)
        droppedFrames.store(0, ordering: .releasing)
        ioCallbacks.store(0, ordering: .releasing)
        underruns.store(0, ordering: .releasing)
    }

    func snapshotStats() -> Stats {
        Stats(framesWritten: framesWritten.load(ordering: .relaxed),
              droppedFrames: droppedFrames.load(ordering: .relaxed),
              ioCallbacks: ioCallbacks.load(ordering: .relaxed),
              underruns: underruns.load(ordering: .relaxed))
    }

    func push(_ samples: [Float], now: UInt64 = MonotonicClock.nanos()) {
        guard !samples.isEmpty else { return }
        let r = readIndex.load(ordering: .acquiring)
        let w = writeIndex.load(ordering: .relaxed)
        let available = max(0, w - r)
        let free = max(0, (capacity - 1) - available)
        let count = min(samples.count, free)
        if count > 0 {
            for i in 0..<count {
                storage[(w + i) % capacity] = samples[i]
            }
            // Only refresh freshness when samples actually entered the ring, so a stalled
            // consumer cannot keep stale audio artificially fresh. Stored before `writeIndex`, so
            // a consumer that sees these samples also sees their time (see `render`).
            lastWriteNanos.store(now, ordering: .releasing)
            writeIndex.store(w + count, ordering: .releasing)
            framesWritten.wrappingAdd(UInt64(count), ordering: .relaxed)
        }
        if count < samples.count {
            droppedFrames.wrappingAdd(UInt64(samples.count - count), ordering: .relaxed)
        }
    }

    /// Real-time audio thread pull. Fills with silence on inactive, stale (> 500 ms), or underrun.
    /// Drops oldest samples from the consumer side if buffered latency exceeds `maxBufferedFrames`,
    /// and all of them once they are stale, so a ring that filled during a stall has room again.
    func render(into output: UnsafeMutablePointer<Float>, frames: Int, channels: Int,
                now: UInt64 = MonotonicClock.nanos()) {
        guard frames > 0, channels > 0 else { return }
        ioCallbacks.wrappingAdd(1, ordering: .relaxed)
        let total = frames * channels
        guard active.load(ordering: .acquiring) else {
            output.initialize(repeating: 0, count: total)
            return
        }
        // `writeIndex` first: a stale time then covers every sample before `w`, and a push landing
        // in between is never discarded with them.
        let w = writeIndex.load(ordering: .acquiring)
        let lastWrite = lastWriteNanos.load(ordering: .acquiring)
        // A push after `now` was read makes `lastWrite` the later of the two: fresh, not stale.
        if lastWrite == 0 || (now > lastWrite && now - lastWrite > staleTimeoutNanos) {
            // `push` drops everything while the ring is full, and so never refreshes the time:
            // without this discard, a stall that filled the ring would mean silence until restart.
            readIndex.store(w, ordering: .releasing)
            output.initialize(repeating: 0, count: total)
            return
        }

        var r = readIndex.load(ordering: .relaxed)
        var available = max(0, w - r)
        if available > maxBufferedFrames {
            r = w - maxBufferedFrames
            available = maxBufferedFrames
        }
        let toCopy = min(frames, available)
        if toCopy < frames {
            underruns.wrappingAdd(1, ordering: .relaxed)
        }

        if channels == 1 {
            for i in 0..<toCopy {
                output[i] = storage[(r + i) % capacity]
            }
            if toCopy < frames {
                (output + toCopy).initialize(repeating: 0, count: frames - toCopy)
            }
        } else {
            for i in 0..<toCopy {
                let sample = storage[(r + i) % capacity]
                let base = i * channels
                for c in 0..<channels {
                    output[base + c] = sample
                }
            }
            if toCopy < frames {
                (output + toCopy * channels).initialize(repeating: 0, count: (frames - toCopy) * channels)
            }
        }
        let nextRead = r + toCopy
        if nextRead != readIndex.load(ordering: .relaxed) {
            readIndex.store(nextRead, ordering: .releasing)
        }
    }
}
