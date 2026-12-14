import CoreMedia
import Foundation
import Synchronization
import Testing
import VantageCore
@testable import VantageClientLogic

/// Guards the memory-lifetime, ordering, and ring-buffer invariants of the client hot paths:
/// zero-copy `CMBlockBuffer` wrapping of non-zero-offset `Data` slices, pointer move coalescing
/// ahead of clicks, audio ring wraparound bulk copies, and ProMotion recovery.
@Suite(.timeLimit(.minutes(1)))
struct ClientRuntimePerformanceTests {
    private static func makeFormatDescription() throws -> CMFormatDescription {
        var format: CMFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCMVideoCodecType_H264,
            width: 64,
            height: 64,
            extensions: nil,
            formatDescriptionOut: &format
        )
        #expect(status == noErr)
        return try #require(format)
    }

    /// Reads every byte out of a sample buffer's `CMBlockBuffer`.
    private static func readBytes(from sampleBuffer: CMSampleBuffer) throws -> Data {
        let blockBuffer = try #require(CMSampleBufferGetDataBuffer(sampleBuffer))
        let length = CMBlockBufferGetDataLength(blockBuffer)
        var out = Data(count: length)
        let status = out.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: length, destination: base)
        }
        #expect(status == kCMBlockBufferNoErr)
        return out
    }

    @Test func sampleBufferPreservesNonZeroDataSliceOffsetAfterCallerDropsData() throws {
        let format = try Self.makeFormatDescription()
        let offset = 137
        let sliceLength = 512
        let expected = Data((0..<sliceLength).map { UInt8(($0 &* 31 &+ 17) & 0xFF) })

        // Build and immediately drop both the parent buffer and its non-zero-offset slice inside
        // an inner scope (and mutate the parent to force CoW separation), then verify the retained
        // CMBlockBuffer still holds the exact slice bytes starting at `offset`.
        let sampleBuffer: CMSampleBuffer = try {
            var full = Data((0..<4096).map { UInt8(($0 &* 7 &+ 3) & 0xFF) })
            full.replaceSubrange(offset..<(offset + sliceLength), with: expected)
            let slice = full[offset..<(offset + sliceLength)]
            #expect(slice.startIndex == offset)
            #expect(slice.count == sliceLength)
            let created = try #require(VideoStreamController.makeSampleBuffer(data: slice, formatDescription: format))
            // Overwrite the original buffer's region after creating the sample buffer to ensure
            // no unretained aliasing or mutation leaks into the CMBlockBuffer.
            full.replaceSubrange(offset..<(offset + sliceLength), with: Data(repeating: 0xAA, count: sliceLength))
            return created
        }()

        let actual = try Self.readBytes(from: sampleBuffer)
        #expect(actual.count == sliceLength)
        #expect(actual == expected)
    }

    @Test func sampleBufferPreservesSmallInlineDataSlice() throws {
        let format = try Self.makeFormatDescription()
        let expected = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07])

        let sampleBuffer: CMSampleBuffer = try {
            var small = Data([0xEE, 0xDD, 0xCC, 0xBB])
            small.append(expected)
            small.append(contentsOf: [0x99, 0x88])
            let slice = small[4..<11]
            #expect(slice.startIndex == 4)
            let created = try #require(VideoStreamController.makeSampleBuffer(data: slice, formatDescription: format))
            small.replaceSubrange(4..<11, with: Data(repeating: 0x00, count: 7))
            return created
        }()

        let actual = try Self.readBytes(from: sampleBuffer)
        #expect(actual == expected)
    }

    @Test @MainActor func moveCoalescingFlushesLatestMoveBeforeInputAndCancelsCleanly() {
        let input = InputController()
        input.viewSize = CGSize(width: 1000, height: 1000)
        input.displayPointSize = CGSize(width: 1000, height: 1000)
        input.moveCoalescingInterval = .seconds(1)

        var sent: [Message] = []
        input.send = { sent.append($0) }

        // First move goes through immediately; subsequent moves within the interval coalesce.
        input.moveAbsolute(viewPoint: CGPoint(x: 100, y: 100), action: .move)
        input.moveAbsolute(viewPoint: CGPoint(x: 200, y: 200), action: .move)
        input.moveAbsolute(viewPoint: CGPoint(x: 350, y: 450), action: .move)
        #expect(sent.count == 1)
        if case .pointerEvent(let first) = sent[0] {
            #expect(first.action == .move)
            #expect(abs(first.x - 100) < 0.01)
            #expect(abs(first.y - 100) < 0.01)
        } else {
            Issue.record("expected initial pointer move")
        }

        // Scrolling flushes the latest coalesced absolute move BEFORE the scroll event.
        input.scroll(deltaX: 0, deltaY: 12, phase: .changed, continuous: true)
        #expect(sent.count == 3)
        if case .pointerEvent(let flushed) = sent[1] {
            #expect(flushed.action == .move)
            #expect(abs(flushed.x - 350) < 0.01)
            #expect(abs(flushed.y - 450) < 0.01)
        } else {
            Issue.record("expected coalesced move to flush before scroll")
        }
        if case .scrollEvent = sent[2] { } else { Issue.record("expected scroll event after flushed move") }

        // Relative moves within the coalescing window accumulate deltas and flush BEFORE a click press.
        sent.removeAll()
        input.relativeOnly = true
        input.moveRelative(translation: CGSize(width: 10, height: 5))
        input.moveRelative(translation: CGSize(width: 4, height: -2))
        input.moveRelative(translation: CGSize(width: 6, height: 7))
        #expect(sent.isEmpty)
        input.press(button: .left)
        #expect(sent.count == 2)
        if sent.count == 2, case .pointerEvent(let flushedRel) = sent[0], case .pointerEvent(let down) = sent[1] {
            #expect(flushedRel.action == .moveBy)
            #expect(flushedRel.x > 0 && flushedRel.y > 0)
            #expect(down.action == .down)
        } else {
            Issue.record("expected accumulated relative move to flush before press")
        }

        // Pending moves cancel cleanly without sending.
        sent.removeAll()
        input.moveRelative(translation: CGSize(width: 8, height: 4))
        input.moveRelative(translation: CGSize(width: 8, height: 4))
        #expect(sent.isEmpty)
        input.cancelPendingMoves()
        input.flushPendingMoves()
        #expect(sent.isEmpty)
    }

    @Test func audioJitterBufferBulkCopySurvivesRingWraparound() {
        let buffer = AudioJitterBuffer(sampleRate: 48_000, minTargetMs: 10, maxTargetMs: 40, initialTargetMs: 10)
        let packetFrames = 480
        let renderFrames = 240
        var stereo = [Float](repeating: 0, count: packetFrames * 2)
        var left = [Float](repeating: 0, count: renderFrames)
        var right = [Float](repeating: 0, count: renderFrames)

        // Push & render > 70,000 frames (> 65,536 capacity) to exercise both push and copy wraparound.
        var produced = 0
        var rendered = 0
        for _ in 0..<160 {
            for i in 0..<packetFrames {
                let sample = Float((produced + i) % 1000) / 1000.0
                stereo[i * 2] = sample
                stereo[i * 2 + 1] = -sample
            }
            let captureNanos = UInt64(Double(produced) / 48_000 * 1e9)
            stereo.withUnsafeBufferPointer { buffer.push($0, channels: 2, captureNanos: captureNanos) }
            produced += packetFrames

            for _ in 0..<2 {
                left.withUnsafeMutableBufferPointer { l in
                    right.withUnsafeMutableBufferPointer { r in
                        buffer.render(left: l.baseAddress!, right: r.baseAddress!, frames: renderFrames)
                    }
                }
                for i in 0..<renderFrames {
                    #expect(left[i].isFinite && right[i].isFinite)
                    #expect(abs(left[i] + right[i]) < 1e-4)
                }
                rendered += renderFrames
            }
        }
        #expect(rendered > 70_000)
        #expect(buffer.stats.overflows == 0)
    }

    @Test func displayFrameRateRecoversAfterTemporaryThrottlingClears() {
        #expect(DisplayFrameRate.targetFPS(screenMaximum: 120, isLowPowerMode: true, thermalState: .nominal) == 60)
        #expect(DisplayFrameRate.targetFPS(screenMaximum: 120, isLowPowerMode: false, thermalState: .serious) == 60)
        #expect(DisplayFrameRate.targetFPS(screenMaximum: 120, isLowPowerMode: false, thermalState: .critical) == 60)
        #expect(DisplayFrameRate.targetFPS(screenMaximum: 120, isLowPowerMode: false, thermalState: .fair) == 120)
        #expect(DisplayFrameRate.targetFPS(screenMaximum: 120, isLowPowerMode: false, thermalState: .nominal) == 120)
        #expect(DisplayFrameRate.targetFPS(screenMaximum: 60, isLowPowerMode: false, thermalState: .nominal) == 60)
    }
}
