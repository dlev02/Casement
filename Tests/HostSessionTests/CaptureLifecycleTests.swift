import Foundation
import Testing
import VantageCore
@testable import VantageHostSession

/// The capture lifecycle on a fake clock and a fake frame source: the rules a frozen or missing
/// picture depends on, which the loopback tests can only wait for in real time.
struct CaptureLifecycleTests {
    private let t0 = ContinuousClock.now
    private let select = SelectDisplay(selection: .fitViewport(Viewport(widthPoints: 1210, heightPoints: 834, scale: 2)),
                                       targetFPS: 60, quality: .auto, preferredCodec: .h264)
    private let display = DisplayInfo(id: 7, name: "Studio Display", pixelWidth: 2420, pixelHeight: 1668, pointWidth: 1210, pointHeight: 834,
                                      scale: 2, originX: 0, originY: 0, isMain: true, isBuiltIn: false, isVirtual: false, refreshRate: 60)
    private let awake = HostStatus(isScreenLocked: false, isSecureInputActive: false, inputPath: .native, isDisplayAsleep: false)
    private let asleep = HostStatus(isScreenLocked: false, isSecureInputActive: false, inputPath: .native, isDisplayAsleep: true)

    @Test func unlockRefreshesLiveMicOnceAfterTheHostStatus() {
        var lifecycle = CaptureLifecycle(restartsByDisplayID: true)
        let locked = HostStatus(isScreenLocked: true, isSecureInputActive: false, inputPath: .native)
        #expect(!lifecycle.handle(.statusChanged(awake), now: t0).contains(.refreshLiveMicStatus))
        #expect(!lifecycle.handle(.statusChanged(locked), now: t0).contains(.refreshLiveMicStatus))
        let decisions = lifecycle.handle(.statusChanged(awake), now: t0)
        #expect(decisions.suffix(2).elementsEqual([.sendStatus(lifecycle.currentStatus), .refreshLiveMicStatus]))
        #expect(!lifecycle.handle(.statusChanged(awake), now: t0).contains(.refreshLiveMicStatus))
    }

    private func starts(_ decisions: [CaptureLifecycle.Decision]) -> [CaptureLifecycle.StartRequest] {
        decisions.compactMap { if case .startCapture(let request) = $0 { request } else { nil } }
    }

    private func statuses(_ decisions: [CaptureLifecycle.Decision]) -> [HostStatus] {
        decisions.compactMap { if case .sendStatus(let status) = $0 { status } else { nil } }
    }

    /// A streaming session: the device asked, capture came up and framed.
    private func streaming() -> CaptureLifecycle {
        var lifecycle = CaptureLifecycle(restartsByDisplayID: true)
        _ = lifecycle.handle(.selectionRequested(select), now: t0)
        _ = lifecycle.handle(.statusChanged(awake), now: t0)
        _ = lifecycle.handle(.captureStarted(display: display, codec: .h264), now: t0)
        _ = lifecycle.handle(.frameArrived, now: t0)
        return lifecycle
    }

    @Test func aRequestStartsMonitoringThenCaptureAndOnlyOneStartRunsAtATime() {
        var lifecycle = CaptureLifecycle(restartsByDisplayID: true)
        let first = lifecycle.handle(.selectionRequested(select), now: t0)
        #expect(first.first == .beginMonitoring)
        #expect(starts(first) == [CaptureLifecycle.StartRequest(targets: [select], reason: "device asked for a display", wakesSleepingDisplay: true)])
        #expect(lifecycle.isStarting)
        // A second request while starting waits, then goes out once the first reports back.
        let other = SelectDisplay(selection: .display(7), targetFPS: 30, quality: .auto)
        #expect(starts(lifecycle.handle(.selectionRequested(other), now: t0)).isEmpty)
        let after = lifecycle.handle(.captureStarted(display: display, codec: .h264), now: t0)
        #expect(starts(after).map(\.targets) == [[other]])
        #expect(lifecycle.wanted?.targetFPS == 30)
        // While the capture hasn't framed, the watchdog ticks; once it has, it rests.
        _ = lifecycle.handle(.captureStarted(display: display, codec: .h264), now: t0)
        #expect(lifecycle.wantsTicks)
        _ = lifecycle.handle(.frameArrived, now: t0)
        #expect(!lifecycle.wantsTicks)
    }

    /// Seen 2026-11-30 with the lid closed at the lock screen: every virtual display started and
    /// sent nothing. After two silent starts the session drops the virtual display for the main one.
    @Test func silentVirtualDisplaysAreGivenUpForTheMainDisplay() {
        var virtualSelect = select
        virtualSelect.useVirtualDisplay = true
        let virtual = DisplayInfo(id: 76, name: "Casement Virtual", pixelWidth: 2420, pixelHeight: 1668, pointWidth: 1210, pointHeight: 834,
                                  scale: 2, originX: 0, originY: 0, isMain: true, isBuiltIn: false, isVirtual: true, refreshRate: 60)
        var lifecycle = CaptureLifecycle(restartsByDisplayID: true)
        _ = lifecycle.handle(.selectionRequested(virtualSelect), now: t0)
        _ = lifecycle.handle(.statusChanged(awake), now: t0)
        var clock = t0
        var all: [CaptureLifecycle.Decision] = []
        var lastStart: CaptureLifecycle.StartRequest?
        // Each start comes up on the virtual display and frames nothing; tick until two are given up.
        for _ in 0..<200 where !lifecycle.virtualDisplayAbandoned || lastStart == nil || lastStart!.targets.contains(where: { $0.useVirtualDisplay == true }) {
            if !lifecycle.isCapturing, lifecycle.isStarting {
                _ = lifecycle.handle(.captureStarted(display: virtual, codec: .h264), now: clock)
            }
            clock += .milliseconds(250)
            let decisions = lifecycle.handle(.tick, now: clock)
            all += decisions
            if let start = starts(decisions).last { lastStart = start }
        }
        #expect(lifecycle.virtualDisplayAbandoned)
        #expect(all.contains { if case .abandonVirtualDisplay = $0 { true } else { false } })
        // The start after giving up asks for the plain request, and not the dead display by id.
        let targets = lastStart?.targets ?? []
        #expect(!targets.isEmpty && targets.allSatisfy { $0.useVirtualDisplay != true })
        #expect(!targets.contains { $0.selection == .display(76) })
        // A later request from the device (a rotation) doesn't bring the virtual display back.
        _ = lifecycle.handle(.captureStarted(display: display, codec: .h264), now: clock)
        _ = lifecycle.handle(.frameArrived, now: clock)
        let rotated = lifecycle.handle(.selectionRequested(virtualSelect), now: clock + .seconds(10))
        #expect(starts(rotated).flatMap(\.targets).allSatisfy { $0.useVirtualDisplay != true })
    }

    @Test func sleepStopsCaptureAndWakeRestartsItWithTheSameCodec() {
        var lifecycle = streaming()
        let slept = lifecycle.handle(.statusChanged(asleep), now: t0 + .seconds(10))
        #expect(slept.contains(.stopCapture(reason: "display asleep")))
        #expect(statuses(slept) == [HostStatus(isScreenLocked: false, isSecureInputActive: false, inputPath: .native, isDisplayAsleep: true, isScreenUnavailable: false)])
        #expect(!lifecycle.isCapturing && lifecycle.isDisplayAsleep && !lifecycle.wantsTicks)
        // Input while asleep wakes the display instead of landing; releases still land; the moment
        // after Sleep Display is the hand that chose it.
        _ = lifecycle.handle(.sleepRequested, now: t0 + .seconds(10))
        #expect(lifecycle.admitsInput(isRelease: false, now: t0 + .seconds(11)) == .drop)
        #expect(lifecycle.admitsInput(isRelease: true, now: t0 + .seconds(11)) == .deliver)
        #expect(lifecycle.admitsInput(isRelease: false, now: t0 + .seconds(13)) == .wakeThenDrop)
        // The same asleep status again says nothing new to the device.
        #expect(statuses(lifecycle.handle(.statusChanged(asleep), now: t0 + .seconds(12))).isEmpty)

        let woke = lifecycle.handle(.statusChanged(awake), now: t0 + .seconds(20))
        #expect(statuses(woke).first?.isDisplayAsleep == false)
        let restart = try? #require(starts(woke).first)
        #expect(restart?.reason == "display woke")
        // The display it was on first, keeping the codec it was streaming, then the device's own choice.
        #expect(restart?.targets.map(\.selection) == [.display(7), select.selection])
        #expect(restart?.targets.first?.preferredCodec == .h264)
        #expect(lifecycle.admitsInput(isRelease: false, now: t0 + .seconds(20)) == .deliver)
    }

    @Test func aWakeWithCaptureStillRunningAsksForAKeyframe() {
        // The monitor said asleep while a start was under way, and the start came up anyway (the
        // panel woke before the monitor noticed): the wake has nothing to restart, so the picture
        // gets a keyframe instead.
        var lifecycle = CaptureLifecycle(restartsByDisplayID: true)
        _ = lifecycle.handle(.selectionRequested(select), now: t0)
        _ = lifecycle.handle(.statusChanged(asleep), now: t0)
        _ = lifecycle.handle(.captureStarted(display: display, codec: .h264), now: t0 + .seconds(1))
        let woke = lifecycle.handle(.statusChanged(awake), now: t0 + .seconds(2))
        #expect(woke.contains(.requestKeyframe))
        #expect(starts(woke).isEmpty)
    }

    @Test func aMissingPictureIsRetriedWithBackoffExplainedAfterThreeSecondsAndClearedByAFrame() {
        var lifecycle = CaptureLifecycle(restartsByDisplayID: true)
        _ = lifecycle.handle(.selectionRequested(select), now: t0)
        _ = lifecycle.handle(.statusChanged(awake), now: t0)
        let failed = lifecycle.handle(.captureFailed(reason: "no displays"), now: t0)
        #expect(statuses(failed).isEmpty) // the awake status already went out, and nothing changed yet
        #expect(lifecycle.wantsTicks)

        // Retries at 0.5, 1, 2, 4, 5, 5 s after each failure.
        var now = t0
        var retriesAt: [Duration] = []
        var told: [Duration] = []
        while now - t0 < .seconds(20) {
            now += .milliseconds(250)
            let decisions = lifecycle.handle(.tick, now: now)
            if let start = starts(decisions).first {
                #expect(start.wakesDarkPanel && start.reason.hasPrefix("capture unavailable for"))
                retriesAt.append(now - t0)
                _ = lifecycle.handle(.captureFailed(reason: "no displays"), now: now)
            }
            if statuses(decisions).contains(where: { $0.isScreenUnavailable == true }) { told.append(now - t0) }
        }
        #expect(retriesAt.prefix(6) == [.milliseconds(500), .milliseconds(1500), .milliseconds(3500), .milliseconds(7500), .milliseconds(12500), .milliseconds(17500)])
        #expect(told == [.seconds(3)]) // said once, not on every tick

        // The next retry comes up and frames: the note clears, once.
        let start = lifecycle.handle(.tick, now: now + .seconds(5))
        #expect(!starts(start).isEmpty)
        _ = lifecycle.handle(.captureStarted(display: display, codec: .h264), now: now + .seconds(5))
        let back = lifecycle.handle(.frameArrived, now: now + .seconds(6))
        #expect(statuses(back) == [HostStatus(isScreenLocked: false, isSecureInputActive: false, inputPath: .native, isDisplayAsleep: false, isScreenUnavailable: false)])
        #expect(!lifecycle.wantsTicks)
        #expect(statuses(lifecycle.handle(.frameArrived, now: now + .seconds(7))).isEmpty)
    }

    private func ends(_ decisions: [CaptureLifecycle.Decision]) -> [String] {
        decisions.compactMap { if case .endSession(let reason) = $0 { reason } else { nil } }
    }

    /// Issue #48: a failing encoder is replaced after 0.5, 1, 2 and 4 s, even though each new
    /// capture frames at once (which resets the ordinary backoff), and the fifth failure in a row
    /// ends the session. One that works in between starts the count over.
    @Test func aFailingEncoderIsReplacedWithAGrowingWaitAndTheSessionEndsAfterFive() {
        var lifecycle = streaming()
        var now = t0
        var replacedAfter: [Duration] = []
        var ended: [String] = []
        for _ in 0 ..< 10 where ended.isEmpty {
            let failedAt = now
            let failed = lifecycle.handle(.encoderFailed(reason: "encoder error -12903"), now: now)
            #expect(failed.first == .stopCapture(reason: "encoder error -12903"))
            ended = ends(failed)
            guard ended.isEmpty else { break }
            while starts(lifecycle.handle(.tick, now: now + .milliseconds(250))).isEmpty {
                now += .milliseconds(250)
                #expect(now - failedAt < .seconds(10))
            }
            now += .milliseconds(250)
            replacedAfter.append(now - failedAt)
            _ = lifecycle.handle(.captureStarted(display: display, codec: .h264), now: now)
            _ = lifecycle.handle(.frameArrived, now: now)
        }
        #expect(replacedAfter == [.milliseconds(500), .seconds(1), .seconds(2), .seconds(4)])
        #expect(ends(ended.map { CaptureLifecycle.Decision.endSession(reason: $0) }) == ["This Mac's video encoder stopped working."])
        // Nothing starts again, and the watchdog rests.
        #expect(!lifecycle.wantsTicks)
        #expect(starts(lifecycle.handle(.tick, now: now + .seconds(10))).isEmpty)
        #expect(starts(lifecycle.handle(.displaysChanged, now: now + .seconds(11))).isEmpty)

        // An encoder that works between failures starts the count over.
        var healthy = streaming()
        for round in 0 ..< 8 {
            let at = t0 + .seconds(round * 10)
            #expect(ends(healthy.handle(.encoderFailed(reason: "dropped"), now: at)).isEmpty)
            _ = healthy.handle(.tick, now: at + .seconds(1))
            _ = healthy.handle(.captureStarted(display: display, codec: .h264), now: at + .seconds(1))
            _ = healthy.handle(.encoderWorked, now: at + .seconds(1))
        }
    }

    /// An encoder that can't even be made counts the same way, so a Mac whose VideoToolbox refuses
    /// every session isn't asked again and again for as long as the device waits.
    @Test func anEncoderThatWontStartEndsTheSessionAfterFive() {
        var lifecycle = CaptureLifecycle(restartsByDisplayID: true)
        _ = lifecycle.handle(.selectionRequested(select), now: t0)
        _ = lifecycle.handle(.statusChanged(awake), now: t0)
        var now = t0
        var attempts = 1
        var ended = ends(lifecycle.handle(.captureFailed(reason: "sessionCreateFailed(-12902)", encoder: true), now: now))
        while ended.isEmpty, now - t0 < .seconds(60) {
            now += .milliseconds(250)
            if !starts(lifecycle.handle(.tick, now: now)).isEmpty {
                attempts += 1
                ended = ends(lifecycle.handle(.captureFailed(reason: "sessionCreateFailed(-12902)", encoder: true), now: now))
            }
        }
        #expect(attempts == CaptureLifecycle.Timing().encoderFailureLimit)
        #expect(ended == ["This Mac's video encoder stopped working."])
        #expect(now - t0 == .milliseconds(7500))
    }

    @Test func aCaptureThatStartsButNeverFramesCountsAsFailedAfterFiveSeconds() {
        var lifecycle = CaptureLifecycle(restartsByDisplayID: true)
        _ = lifecycle.handle(.selectionRequested(select), now: t0)
        _ = lifecycle.handle(.statusChanged(awake), now: t0)
        _ = lifecycle.handle(.captureStarted(display: display, codec: .h264), now: t0)
        #expect(lifecycle.wantsTicks && lifecycle.isCapturing)
        #expect(lifecycle.handle(.tick, now: t0 + .seconds(4)).isEmpty)
        let gaveUp = lifecycle.handle(.tick, now: t0 + .milliseconds(5250))
        #expect(gaveUp.contains(.stopCapture(reason: "capture started but sent no frames")))
        #expect(!lifecycle.isCapturing && lifecycle.wantsTicks)
        // Then the usual watchdog: a retry half a second on, the device told at three.
        #expect(!starts(lifecycle.handle(.tick, now: t0 + .milliseconds(5750))).isEmpty)
        _ = lifecycle.handle(.captureFailed(reason: "still nothing"), now: t0 + .milliseconds(5750))
        let told = lifecycle.handle(.tick, now: t0 + .milliseconds(8250))
        #expect(statuses(told).first?.isScreenUnavailable == true)
    }

    @Test func retryFromTheDeviceStartsAtOnceAndDisplaysChangedIsDebounced() {
        var lifecycle = CaptureLifecycle(restartsByDisplayID: false)
        _ = lifecycle.handle(.selectionRequested(select), now: t0)
        _ = lifecycle.handle(.statusChanged(awake), now: t0)
        _ = lifecycle.handle(.captureFailed(reason: "no displays"), now: t0)
        let retry = lifecycle.handle(.wakeRequested, now: t0 + .milliseconds(100))
        #expect(retry.first == .wakeDisplay(reason: "Wake command"))
        // Synthetic displays are made per request: the only target is the device's own choice.
        #expect(starts(retry).first?.targets.map(\.selection) == [select.selection])
        _ = lifecycle.handle(.captureStarted(display: display, codec: .h264), now: t0 + .milliseconds(200))
        // Displays changing right after a start is the same wake; a little later it's a restart.
        #expect(starts(lifecycle.handle(.displaysChanged, now: t0 + .seconds(1))).isEmpty)
        #expect(starts(lifecycle.handle(.displaysChanged, now: t0 + .seconds(3))).first?.reason == "displays changed")
    }

    @Test func aRestartWhoseEveryTargetFailsEntersRecoveryAfterSuccessfulStreaming() {
        // Streaming, then the displays change: the restart stops the real capture, and every
        // replacement target fails. The old capture is gone, so recovery must run as if the
        // picture were lost: retries with backoff, and the device told after three seconds.
        var lifecycle = streaming()
        let restart = lifecycle.handle(.displaysChanged, now: t0 + .seconds(3))
        #expect(starts(restart).first?.reason == "displays changed")
        #expect(!lifecycle.isCapturing) // the start replaces it; nothing is running meanwhile
        _ = lifecycle.handle(.captureFailed(reason: "no displays"), now: t0 + .seconds(3))
        #expect(lifecycle.wantsTicks && !lifecycle.isCapturing)
        var now = t0 + .seconds(3)
        var retries: [Duration] = []
        var told: [Duration] = []
        while now - t0 < .seconds(23) {
            now += .milliseconds(250)
            let decisions = lifecycle.handle(.tick, now: now)
            if !starts(decisions).isEmpty {
                retries.append(now - t0 - .seconds(3))
                _ = lifecycle.handle(.captureFailed(reason: "no displays"), now: now)
            }
            if statuses(decisions).contains(where: { $0.isScreenUnavailable == true }) { told.append(now - t0 - .seconds(3)) }
        }
        #expect(retries.prefix(3) == [.milliseconds(500), .milliseconds(1500), .milliseconds(3500)])
        #expect(told == [.seconds(3)])
    }

    @Test func aFrameDeliveredWhileTheStartIsUnderWayCountsForTheWatchdog() {
        // The source delivers its first frame before the start reports back (ScreenCaptureKit
        // can, and so can the stream config send). On a still screen no second frame follows,
        // so forgetting it would have the watchdog stop a working capture at 5 s.
        var lifecycle = CaptureLifecycle(restartsByDisplayID: true)
        _ = lifecycle.handle(.selectionRequested(select), now: t0)
        _ = lifecycle.handle(.statusChanged(awake), now: t0)
        #expect(lifecycle.isStarting)
        _ = lifecycle.handle(.frameArrived, now: t0 + .milliseconds(100))
        _ = lifecycle.handle(.captureStarted(display: display, codec: .h264), now: t0 + .milliseconds(200))
        #expect(lifecycle.isCapturing && !lifecycle.wantsTicks)
        #expect(lifecycle.handle(.tick, now: t0 + .milliseconds(5500)).isEmpty)
        #expect(lifecycle.isCapturing)
        // A frame before a start that then fails says nothing about the next start.
        _ = lifecycle.handle(.displaysChanged, now: t0 + .seconds(10))
        _ = lifecycle.handle(.frameArrived, now: t0 + .seconds(10))
        _ = lifecycle.handle(.captureFailed(reason: "no displays"), now: t0 + .seconds(10))
        _ = lifecycle.handle(.tick, now: t0 + .milliseconds(10500))
        _ = lifecycle.handle(.captureStarted(display: display, codec: .h264), now: t0 + .milliseconds(10600))
        #expect(lifecycle.wantsTicks)
    }

    @Test func aFrameFromATargetThatThenFailsIsNoCreditToTheTargetAfterIt() {
        // A restart tries two targets. The first delivers a frame and then throws (the stream
        // config didn't send, the display went away); the second comes up and never frames. The
        // credit for that frame belongs to the first target alone: the second must still be
        // watched, and given up on at 5 s, or a capture with no picture runs for good.
        var lifecycle = streaming()
        let restart = lifecycle.handle(.displaysChanged, now: t0 + .seconds(3))
        #expect(starts(restart).first?.targets.count == 2)
        _ = lifecycle.handle(.captureAttemptBegan, now: t0 + .seconds(3))
        _ = lifecycle.handle(.frameArrived, now: t0 + .milliseconds(3100))
        _ = lifecycle.handle(.captureAttemptBegan, now: t0 + .milliseconds(3200)) // the first target failed; the next is tried
        _ = lifecycle.handle(.captureStarted(display: display, codec: .h264), now: t0 + .milliseconds(3300))
        #expect(lifecycle.isCapturing && lifecycle.wantsTicks)
        let gaveUp = lifecycle.handle(.tick, now: t0 + .milliseconds(8600))
        #expect(gaveUp.contains(.stopCapture(reason: "capture started but sent no frames")))
        #expect(!lifecycle.isCapturing)
    }

    @Test func aRestartDuringRecoveryCountsItsWaitFromItsOwnEnd() {
        // Capture failed at 0 (the first retry is due at 0.5 s). The displays change at 0.25 s and
        // the start that triggers takes until 3 s to fail. The next retry waits its 0.5 s from
        // then (a displays-changed start keeps the current delay, as a state change does),
        // not from the deadline the failure at 0 set, which would retry at once at 3 s.
        var lifecycle = CaptureLifecycle(restartsByDisplayID: true)
        _ = lifecycle.handle(.selectionRequested(select), now: t0)
        _ = lifecycle.handle(.statusChanged(awake), now: t0)
        _ = lifecycle.handle(.captureFailed(reason: "no displays"), now: t0)
        #expect(starts(lifecycle.handle(.displaysChanged, now: t0 + .milliseconds(250))).first?.reason == "displays changed")
        #expect(starts(lifecycle.handle(.tick, now: t0 + .milliseconds(500))).isEmpty) // one start at a time
        _ = lifecycle.handle(.captureFailed(reason: "no displays"), now: t0 + .seconds(3))
        #expect(starts(lifecycle.handle(.tick, now: t0 + .seconds(3))).isEmpty)
        #expect(starts(lifecycle.handle(.tick, now: t0 + .milliseconds(3250))).isEmpty)
        #expect(!starts(lifecycle.handle(.tick, now: t0 + .milliseconds(3500))).isEmpty)
        // A device's own request that waited behind a start (the pending takeover) is a recovery
        // attempt too: its wait is counted from when it ends.
        _ = lifecycle.handle(.selectionRequested(select), now: t0 + .milliseconds(3600))
        let took = lifecycle.handle(.captureFailed(reason: "no displays"), now: t0 + .seconds(4))
        #expect(starts(took).first?.reason == "device asked for a display")
        _ = lifecycle.handle(.captureFailed(reason: "no displays"), now: t0 + .seconds(7))
        #expect(starts(lifecycle.handle(.tick, now: t0 + .seconds(7))).isEmpty)
        #expect(!starts(lifecycle.handle(.tick, now: t0 + .seconds(8))).isEmpty)
    }
}
