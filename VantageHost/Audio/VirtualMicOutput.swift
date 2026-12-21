import CoreAudio
import Foundation
import os
import Synchronization
import VantageCore

/// Single-writer CoreAudio output driving the hidden `Casement Microphone Feed` device
/// (`me.drewlevinson.casement.mic.feed`) at 48 kHz mono Float32.
///
/// One active writer lease is allowed per host. Incoming 48 kHz or 16 kHz mono PCM16LE packets
/// are converted to 48 kHz Float32 and placed into a pre-allocated lock-free SPSC ring buffer.
/// The real-time CoreAudio IOProc performs zero allocations, zero locks, and zero logging, and
/// outputs silence immediately on underrun, stop, timeout (> 500 ms), screen lock, or teardown.
nonisolated final class VirtualMicOutput: HostLiveMic, @unchecked Sendable {
    static let shared = VirtualMicOutput()

    static let outputSampleRate: UInt32 = 48_000
    /// 24,000 frames (500 ms at 48 kHz), matching the stale-packet silence timeout.
    private static let ringCapacity = 24_000
    /// Silence output immediately if no packet has arrived within this many nanoseconds (500 ms).
    private static let staleTimeoutNanos: UInt64 = 500_000_000
    /// Maximum jitter cushion we let accumulate before dropping oldest samples (160 ms).
    private static let maxBufferedFrames = 7_680

    private let log = Log(.audio)

    private struct Lease: Sendable {
        var holder: ObjectIdentifier
        var streamID: UUID
    }

    private let leaseLock = NSLock()
    private var lease: Lease?
    private var subscribers: [ObjectIdentifier: @Sendable (LiveMicStatus) -> Void] = [:]
    private var deviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var isStarted = false
    private var ownsHogMode = false
    /// Saved last 16 kHz sample for click-free 3× linear upsampling across packet boundaries.
    private var prevSample16k: Float = 0
    private var hasPrevSample16k = false
    /// Scratch buffer for PCM16 → Float32 conversion (confined to `leaseLock`).
    private var scratch: [Float] = []
    /// Non-RT diagnostic counters (confined to `leaseLock`).
    private var packetsReceived: UInt64 = 0
    private var peakLevel: Float = 0
    private var loggedFirstPacket = false

    /// Pre-allocated lock-free SPSC ring buffer read by the CoreAudio IOProc.
    private let ringBuffer: LiveMicRingBuffer

    init() {
        self.ringBuffer = LiveMicRingBuffer(capacity: Self.ringCapacity,
                                            maxBufferedFrames: Self.maxBufferedFrames,
                                            staleTimeoutNanos: Self.staleTimeoutNanos)
        self.scratch.reserveCapacity(12_288)
    }

    // MARK: HostLiveMic

    func status(for holder: ObjectIdentifier) -> LiveMicStatus {
        let driver = VirtualMicManager.inspect()
        let currentLease = leaseLock.withLock { lease }
        if let currentLease {
            if currentLease.holder == holder {
                return LiveMicStatus(state: .active, streamID: currentLease.streamID)
            }
            return LiveMicStatus(state: .busy, message: "Another device is using Casement Microphone right now.")
        }
        return LiveMicStatus(state: driver.liveMicState, message: driver.clientMessage)
    }

    func start(streamID: UUID, for holder: ObjectIdentifier) -> LiveMicStatus {
        let driver = VirtualMicManager.inspect()
        guard case .ready = driver else {
            return LiveMicStatus(state: driver.liveMicState, message: driver.clientMessage)
        }
        let feedID = VirtualMicManager.feedDeviceID()
        guard feedID != kAudioObjectUnknown else {
            return LiveMicStatus(state: .driverMissing, message: "Restart Core Audio in Casement Host Settings to activate Casement Microphone.")
        }

        return leaseLock.withLock {
            if let existing = lease {
                if existing.holder != holder {
                    return LiveMicStatus(state: .busy, message: "Another device is using Casement Microphone right now.")
                }
                if existing.streamID == streamID, isStarted {
                    return LiveMicStatus(state: .active, streamID: streamID)
                }
                tearDownIOLocked()
            }

            ringBuffer.reset()
            prevSample16k = 0
            hasPrevSample16k = false
            packetsReceived = 0
            peakLevel = 0
            loggedFirstPacket = false

            if !acquireHogMode(feedID) {
                log.error("CasementMic feed device is hogged by another process")
                return LiveMicStatus(state: .busy, message: "Another process is using Casement Microphone right now.")
            }

            var procID: AudioDeviceIOProcID?
            let selfPtr = Unmanaged.passUnretained(self).toOpaque()
            let createStatus = AudioDeviceCreateIOProcID(feedID, Self.ioProcCallback, selfPtr, &procID)
            guard createStatus == noErr, let procID else {
                releaseHogModeIfOwned(feedID)
                log.error("CasementMic IOProc creation failed: \(createStatus, privacy: .public)")
                return LiveMicStatus(state: .unavailable, message: "Casement Host couldn't open Casement Microphone.")
            }

            ringBuffer.setActive(true)
            let startStatus = AudioDeviceStart(feedID, procID)
            guard startStatus == noErr else {
                ringBuffer.setActive(false)
                AudioDeviceDestroyIOProcID(feedID, procID)
                releaseHogModeIfOwned(feedID)
                log.error("CasementMic AudioDeviceStart failed: \(startStatus, privacy: .public)")
                if startStatus == kAudioDevicePermissionsError || startStatus == OSStatus(EAGAIN) {
                    return LiveMicStatus(state: .busy, message: "Another process is using Casement Microphone right now.")
                }
                return LiveMicStatus(state: .unavailable, message: "Casement Host couldn't start Casement Microphone.")
            }

            lease = Lease(holder: holder, streamID: streamID)
            deviceID = feedID
            ioProcID = procID
            isStarted = true
            log.info("CasementMic live feed started (stream \(streamID.uuidString, privacy: .public))")
            return LiveMicStatus(state: .active, streamID: streamID)
        }
    }

    func write(_ audio: LiveMicAudio, for holder: ObjectIdentifier) {
        guard audio.pcm16.count >= 2, audio.pcm16.count % 2 == 0,
              audio.sampleRate == 48_000 || audio.sampleRate == 16_000 else {
            return
        }
        leaseLock.withLock {
            guard isStarted, let active = lease, active.holder == holder, active.streamID == audio.streamID else {
                return
            }
            convertTo48kFloat(audio.pcm16, sampleRate: audio.sampleRate)
            guard !scratch.isEmpty else { return }
            packetsReceived += 1
            var packetPeak: Float = 0
            for sample in scratch {
                let magnitude = abs(sample)
                if magnitude > packetPeak { packetPeak = magnitude }
            }
            if packetPeak > peakLevel { peakLevel = packetPeak }
            if !loggedFirstPacket {
                loggedFirstPacket = true
                log.info("CasementMic first packet received (rate \(audio.sampleRate, privacy: .public) Hz, frames \(self.scratch.count, privacy: .public), peak \(String(format: "%.3f", packetPeak), privacy: .public))")
            }
            ringBuffer.push(scratch)
        }
    }

    func stop(streamID: UUID?, for holder: ObjectIdentifier) {
        let notifications: [(@Sendable (LiveMicStatus) -> Void, LiveMicStatus)] = leaseLock.withLock {
            guard let active = lease, active.holder == holder else { return [] }
            if let streamID, active.streamID != streamID { return [] }
            log.info("CasementMic live feed stopped (stream \(active.streamID.uuidString, privacy: .public))")
            tearDownIOLocked()
            let driver = VirtualMicManager.inspect()
            let refreshed = LiveMicStatus(state: driver.liveMicState, message: driver.clientMessage)
            return subscribers.compactMap { id, notify in
                guard id != holder else { return nil }
                return (notify, refreshed)
            }
        }
        for (notify, status) in notifications {
            notify(status)
        }
    }

    func sessionEnded(_ holder: ObjectIdentifier) {
        unsubscribe(holder)
        stop(streamID: nil, for: holder)
    }

    func subscribe(_ holder: ObjectIdentifier, onChange: @escaping @Sendable (LiveMicStatus) -> Void) {
        leaseLock.withLock {
            subscribers[holder] = onChange
        }
    }

    func unsubscribe(_ holder: ObjectIdentifier) {
        _ = leaseLock.withLock {
            subscribers.removeValue(forKey: holder)
        }
    }

    // MARK: Internals

    private func tearDownIOLocked() {
        ringBuffer.setActive(false)
        prevSample16k = 0
        hasPrevSample16k = false
        let dev = deviceID
        let proc = ioProcID
        let started = isStarted
        lease = nil
        deviceID = kAudioObjectUnknown
        ioProcID = nil
        isStarted = false

        if let proc, dev != kAudioObjectUnknown {
            if started { AudioDeviceStop(dev, proc) }
            AudioDeviceDestroyIOProcID(dev, proc)
        }
        if dev != kAudioObjectUnknown {
            releaseHogModeIfOwned(dev)
        }
        if started || packetsReceived > 0 {
            let stats = ringBuffer.snapshotStats()
            log.info("CasementMic summary: packets=\(self.packetsReceived, privacy: .public) framesWritten=\(stats.framesWritten, privacy: .public) droppedFrames=\(stats.droppedFrames, privacy: .public) peak=\(String(format: "%.3f", self.peakLevel), privacy: .public) ioCallbacks=\(stats.ioCallbacks, privacy: .public) underruns=\(stats.underruns, privacy: .public)")
        }
        packetsReceived = 0
        peakLevel = 0
        loggedFirstPacket = false
        ringBuffer.reset()
    }

    private func acquireHogMode(_ feedID: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyHogMode,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let myPid = getpid()
        var currentOwner: pid_t = -1
        var size = UInt32(MemoryLayout<pid_t>.size)
        if AudioObjectGetPropertyData(feedID, &address, 0, nil, &size, &currentOwner) == noErr {
            if currentOwner == myPid {
                ownsHogMode = true
                return true
            }
            if currentOwner != -1 {
                return false
            }
        }

        // Setting kAudioDevicePropertyHogMode toggles ownership when available (-1 -> myPid).
        var requestedPid = myPid
        let status = AudioObjectSetPropertyData(feedID, &address, 0, nil, size, &requestedPid)
        var verifiedOwner: pid_t = -1
        size = UInt32(MemoryLayout<pid_t>.size)
        if status == noErr,
           AudioObjectGetPropertyData(feedID, &address, 0, nil, &size, &verifiedOwner) == noErr {
            if verifiedOwner == myPid {
                ownsHogMode = true
                return true
            }
            if verifiedOwner != -1 {
                return false
            }
        }
        // If HAL didn't grant Hog Mode (e.g. policy disables hog mode), still allow start unless
        // another process explicitly owns Hog Mode; the driver's ProcessOutput guard isolates audio.
        ownsHogMode = false
        return true
    }

    private func releaseHogModeIfOwned(_ feedID: AudioObjectID) {
        guard ownsHogMode else { return }
        ownsHogMode = false
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyHogMode,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let myPid = getpid()
        var currentOwner: pid_t = -1
        var size = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(feedID, &address, 0, nil, &size, &currentOwner) == noErr,
              currentOwner == myPid else {
            return
        }
        var togglePid = myPid
        _ = AudioObjectSetPropertyData(feedID, &address, 0, nil, size, &togglePid)
    }

    /// Converts PCM16LE mono at 48 kHz or 16 kHz into 48 kHz Float32 in `scratch`.
    private func convertTo48kFloat(_ data: Data, sampleRate: UInt32) {
        let sampleCount = data.count / 2
        scratch.removeAll(keepingCapacity: true)
        if sampleRate == 48_000 {
            scratch.reserveCapacity(sampleCount)
            data.withUnsafeBytes { raw in
                for i in 0..<sampleCount {
                    let le = raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                    let value = Float(Int16(littleEndian: le)) / 32768.0
                    scratch.append(max(-1.0, min(1.0, value)))
                }
            }
            return
        }

        // 16 kHz → 48 kHz (3× linear interpolation across packet boundaries).
        scratch.reserveCapacity(sampleCount * 3)
        data.withUnsafeBytes { raw in
            var prev = hasPrevSample16k ? prevSample16k : 0
            for i in 0..<sampleCount {
                let le = raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                let cur = max(-1.0, min(1.0, Float(Int16(littleEndian: le)) / 32768.0))
                if !hasPrevSample16k && i == 0 {
                    prev = cur
                    hasPrevSample16k = true
                }
                scratch.append(prev + (cur - prev) * (1.0 / 3.0))
                scratch.append(prev + (cur - prev) * (2.0 / 3.0))
                scratch.append(cur)
                prev = cur
            }
            prevSample16k = prev
        }
    }

    private static let ioProcCallback: AudioDeviceIOProc = { _, _, _, _, outOutputData, _, inClientData in
        guard let inClientData else { return noErr }
        let output = Unmanaged<VirtualMicOutput>.fromOpaque(inClientData).takeUnretainedValue()
        let bufferList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: outOutputData))
        for index in 0..<bufferList.count {
            guard let ptr = bufferList[index].mData?.assumingMemoryBound(to: Float.self) else { continue }
            let channels = max(1, Int(bufferList[index].mNumberChannels))
            let totalFloats = Int(bufferList[index].mDataByteSize) / MemoryLayout<Float>.size
            let frames = totalFloats / channels
            if index == 0 {
                output.ringBuffer.render(into: ptr, frames: frames, channels: channels)
            } else {
                ptr.initialize(repeating: 0, count: totalFloats)
            }
        }
        return noErr
    }
}

/// Strict single-producer / single-consumer circular buffer for mono Float32 samples between
/// `write()` (sole writer of `writeIndex`) and the CoreAudio IOProc thread (sole writer of
/// `readIndex`). Zero allocations, zero locks, zero logging in `render`.
private nonisolated final class LiveMicRingBuffer: @unchecked Sendable {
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

    func push(_ samples: [Float]) {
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
            writeIndex.store(w + count, ordering: .releasing)
            framesWritten.wrappingAdd(UInt64(count), ordering: .relaxed)
            // Only refresh freshness when samples actually entered the ring, so a stalled
            // consumer cannot keep stale audio artificially fresh.
            lastWriteNanos.store(MonotonicClock.nanos(), ordering: .releasing)
        }
        if count < samples.count {
            droppedFrames.wrappingAdd(UInt64(samples.count - count), ordering: .relaxed)
        }
    }

    /// Real-time audio thread pull. Fills with silence on inactive, stale (> 500 ms), or underrun.
    /// Drops oldest samples from the consumer side if buffered latency exceeds `maxBufferedFrames`.
    func render(into output: UnsafeMutablePointer<Float>, frames: Int, channels: Int) {
        guard frames > 0, channels > 0 else { return }
        ioCallbacks.wrappingAdd(1, ordering: .relaxed)
        let total = frames * channels
        guard active.load(ordering: .acquiring) else {
            output.initialize(repeating: 0, count: total)
            return
        }
        let lastWrite = lastWriteNanos.load(ordering: .acquiring)
        let now = MonotonicClock.nanos()
        if lastWrite == 0 || now &- lastWrite > staleTimeoutNanos {
            output.initialize(repeating: 0, count: total)
            return
        }

        var r = readIndex.load(ordering: .relaxed)
        let w = writeIndex.load(ordering: .acquiring)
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
