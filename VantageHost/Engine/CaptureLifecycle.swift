import Foundation
import VantageCore

/// Keeps a picture coming for one screen session: what the device asked to stream, one capture
/// start at a time (a request made meanwhile takes over afterwards; a start replaces whatever was
/// running, so nothing counts as running until it reports back), the display sleeping and
/// waking, which input a sleeping display admits, the watchdog that brings a missing picture
/// back (0.5 s doubling to 5 s, each wait counted from when the attempt before it ended, whatever
/// asked for that attempt, a "capture started but sent no frames" rule at 5 s that also credits a
/// frame delivered while the start was still under way, to the target it came from, the "screen
/// unavailable" notice at 3 s), and what `HostStatus` the device hears, once per change.
///
/// Pure: events in, decisions out, and the caller's clock (`now`) on every event, so a test
/// drives it with a fake clock and a fake frame source. `HostSession` executes the decisions.
/// The Windows host's session runs the same machine.
nonisolated struct CaptureLifecycle: Sendable {
    /// What a capture start should do: try these targets in order, and first wake the display
    /// when it's asleep (a fresh request) or a panel that's dark (a watchdog retry).
    struct StartRequest: Equatable, Sendable {
        var targets: [SelectDisplay]
        var reason: String
        var wakesSleepingDisplay = false
        var wakesDarkPanel = false
    }

    enum Event: Sendable {
        /// The device asked to stream this.
        case selectionRequested(SelectDisplay)
        /// The session is about to try the next target of a start the lifecycle asked for; frames
        /// from the targets before it (which failed) are no credit to this one.
        case captureAttemptBegan
        /// A start the lifecycle asked for came up on this display with this codec.
        case captureStarted(display: DisplayInfo, codec: VideoCodec)
        /// Every target of a start the lifecycle asked for failed; `encoder` when the last one
        /// failed because the video encoder couldn't be made (it counts toward `encoderFailureLimit`).
        case captureFailed(reason: String, encoder: Bool = false)
        /// The running stream's encoder stopped producing frames (`VideoPacer.hasFailed`).
        case encoderFailed(reason: String)
        /// The stream's encoder produced a frame: the encoder failures in a row start over.
        case encoderWorked
        /// The running capture stopped by itself (ScreenCaptureKit lost the display).
        case captureStopped(reason: String)
        case frameArrived
        /// Lock, secure input, or display sleep, as the status monitor reports it.
        case statusChanged(HostStatus)
        /// The device's Wake command (also Retry while the picture is missing).
        case wakeRequested
        /// The device's Sleep Display command.
        case sleepRequested
        /// The displays woke or changed, as the controller saw it.
        case displaysChanged
        /// 250 ms passed while `wantsTicks`.
        case tick
    }

    enum Decision: Equatable, Sendable {
        /// Start capture (stopping any running one first); report `captureStarted` or `captureFailed`.
        case startCapture(StartRequest)
        /// Stop the running capture and encoder; the lifecycle has already written it off.
        case stopCapture(reason: String)
        /// Tell the device (only sent when it differs from the last one).
        case sendStatus(HostStatus)
        case refreshLiveMicStatus
        case wakeDisplay(reason: String)
        case sleepDisplay
        /// Read lock, secure input and display sleep again now, rather than at the next poll.
        case refreshStatus
        /// Start the session-long pieces: keep-awake and the status monitor, then report its status.
        case beginMonitoring
        /// The next frame should be a keyframe (a wake with capture still running).
        case requestKeyframe
        /// Virtual displays gave no picture: remove the one Casement made (the start that follows
        /// streams the main display instead).
        case abandonVirtualDisplay(reason: String)
        /// The device asked for the stream it already has at another quality: apply it to the
        /// running stream instead of starting capture again.
        case applyQuality(QualityPreset)
        /// Something worth a line in the log.
        case note(String)
        /// Give up on the session: the encoder failed `encoderFailureLimit` times in a row. The
        /// device hears `reason` and doesn't reconnect by itself, so a Mac whose encoder can't
        /// run isn't asked to again and again.
        case endSession(reason: String)
    }

    enum InputVerdict: Equatable, Sendable {
        case deliver
        case drop
        /// Drop it, and wake the display (the input path rate-limits the wake to once a second).
        case wakeThenDrop
    }

    /// Timings, in one place for the tests.
    struct Timing: Sendable {
        /// A started capture with no frame for this long counts as failed.
        var noFrameLimit: Duration = .seconds(5)
        /// The device hears `isScreenUnavailable` after this long without a picture.
        var unavailableNotice: Duration = .seconds(3)
        var firstRetry: Duration = .milliseconds(500)
        var maxRetry: Duration = .seconds(5)
        /// Input in this moment after Sleep Display doesn't wake the display (the hand that chose it).
        var sleepGrace: Duration = .seconds(2)
        /// A restart within this long of a start is the same wake, not a second one.
        var restartDebounce: Duration = .seconds(2)
        /// Starts in a row on a virtual display that sent no frames before the session gives up
        /// on virtual displays and streams the main display.
        var silentVirtualStartLimit = 2
        /// Encoders in a row that failed (wouldn't start, or stopped producing frames) before the
        /// session ends. Between them the wait doubles from `firstRetry`, up to `maxRetry`.
        var encoderFailureLimit = 5
    }

    private struct Running: Sendable {
        var display: DisplayInfo
        var codec: VideoCodec
        var startedAt: ContinuousClock.Instant
        var hasFramed = false
    }

    let timing: Timing
    /// Whether a display chosen by id can be asked for again after a restart (`HostScreen.canRestartByDisplayID`).
    let restartsByDisplayID: Bool

    private(set) var wanted: SelectDisplay?
    private var starting = false
    /// A frame arrived from the target being started, before the start reported back. Reset for
    /// each target the start tries: a frame from one that then failed says nothing about the next.
    private var framedWhileStarting = false
    private var pendingStart: SelectDisplay?
    private var running: Running?
    /// The display and codec of the last capture, which a restart goes back to.
    private var lastDisplay: DisplayInfo?
    private var lastCodec: VideoCodec?
    private var lostAt: ContinuousClock.Instant?
    private var lossReason = ""
    private var nextRetry: ContinuousClock.Instant?
    private var retryDelay: Duration
    /// A recovery attempt (any start while the picture is lost, whatever asked for it) is under
    /// way: its wait is counted from when it ends (`retryAttemptEnded`), so a start that takes
    /// seconds to fail doesn't use the wait up, and a deadline set before it can't retry at once.
    private var retrying = false
    private var screenUnavailable = false
    /// Starts in a row that came up on a virtual display and never sent a frame.
    private var silentVirtualStarts = 0
    /// Virtual displays gave no picture (seen with the lid closed at the lock screen, where
    /// WindowServer streams none of them): the rest of the session streams the main display.
    private(set) var virtualDisplayAbandoned = false
    private var monitoring = false
    /// Encoders in a row that failed; reset by `encoderWorked`.
    private var encoderFailures = 0
    private var displayAsleep = false
    private var sleptAt: ContinuousClock.Instant?
    /// The monitor's last word, and the last status the device was told.
    private var baseStatus: HostStatus?
    private var lastSent: HostStatus?
    /// The status the device last heard, to repeat with a goodbye (`HostSession.sayGoingAway`).
    var lastSentStatus: HostStatus? { lastSent }

    init(restartsByDisplayID: Bool, timing: Timing = Timing()) {
        self.restartsByDisplayID = restartsByDisplayID
        self.timing = timing
        self.retryDelay = timing.firstRetry
    }

    /// A capture is running (started and not stopped since).
    var isCapturing: Bool { running != nil }
    /// A start is under way.
    var isStarting: Bool { starting }
    /// The display being (or last) streamed.
    var display: DisplayInfo? { lastDisplay }
    var isDisplayAsleep: Bool { displayAsleep }
    /// Whether the watchdog needs `tick`s: a capture that hasn't framed yet, or a picture that's
    /// missing while the display is awake.
    var wantsTicks: Bool {
        guard wanted != nil, !displayAsleep else { return false }
        if let running, !running.hasFramed { return true }
        return lostAt != nil
    }

    /// Lock, secure input and display sleep, plus whether the picture is missing while awake.
    var currentStatus: HostStatus {
        var status = baseStatus ?? HostStatus(isScreenLocked: false, isSecureInputActive: false, inputPath: .native)
        status.isScreenUnavailable = screenUnavailable && status.isDisplayAsleep != true
        return status
    }

    /// Whether input may reach the screen now.
    func admitsInput(isRelease: Bool, now: ContinuousClock.Instant) -> InputVerdict {
        guard displayAsleep else { return .deliver }
        if isRelease { return .deliver }
        if let sleptAt, now - sleptAt < timing.sleepGrace { return .drop }
        return .wakeThenDrop
    }

    mutating func handle(_ event: Event, now: ContinuousClock.Instant) -> [Decision] {
        switch event {
        case .selectionRequested(let select):
            // Only the quality changed and the stream is up: no restart, no blank moment.
            if let wanted, running != nil, !starting, pendingStart == nil, select.quality != wanted.quality,
               SelectDisplay(selection: select.selection, targetFPS: select.targetFPS, quality: wanted.quality,
                             preferredCodec: select.preferredCodec, useVirtualDisplay: select.useVirtualDisplay) == wanted {
                self.wanted = select
                return [.applyQuality(select.quality)]
            }
            wanted = select
            var decisions: [Decision] = []
            if !monitoring {
                monitoring = true
                decisions.append(.beginMonitoring)
            }
            decisions += start(targets: [effective(select)], reason: "device asked for a display", wakesSleepingDisplay: true,
                               pendingIfBusy: effective(select))
            return decisions

        case .captureAttemptBegan:
            framedWhileStarting = false
            return []

        case .captureStarted(let display, let codec):
            starting = false
            running = Running(display: display, codec: codec, startedAt: now, hasFramed: framedWhileStarting)
            framedWhileStarting = false
            lastDisplay = display
            lastCodec = codec
            retryAttemptEnded(now: now)
            return startPendingIfAny()

        case .captureFailed(let reason, let encoder):
            starting = false
            framedWhileStarting = false
            lossReason = reason
            if encoder, let end = encoderFailed(now: now) { return end }
            let pending = startPendingIfAny()
            if !pending.isEmpty { return pending }
            retryAttemptEnded(now: now)
            var decisions = unavailable(now: now)
            if encoder { decisions += encoderBackoff(now: now) }
            return decisions

        case .encoderFailed(let reason):
            guard running != nil else { return [] }
            running = nil
            lossReason = reason
            if let end = encoderFailed(now: now) { return [.stopCapture(reason: reason)] + end }
            return [.stopCapture(reason: reason)] + unavailable(now: now) + encoderBackoff(now: now)

        case .encoderWorked:
            encoderFailures = 0
            return []

        case .captureStopped(let reason):
            guard running != nil else { return [] }
            running = nil
            lossReason = reason
            return [.refreshStatus] + unavailable(now: now)

        case .frameArrived:
            // From the capture being started (the session fences frames of a stopped one), or the
            // running one.
            silentVirtualStarts = 0
            if starting, running == nil { framedWhileStarting = true }
            running?.hasFramed = true
            return recovered(now: now)

        case .statusChanged(let status):
            baseStatus = status
            var decisions = sendStatusIfChanged()
            let asleep = status.isDisplayAsleep == true
            guard asleep != displayAsleep else {
                // Capture waiting on something else (a lock screen lists no displays either): try
                // again now that the Mac changed, rather than at the next backoff step.
                if !asleep, running == nil, wanted != nil, !starting {
                    decisions += start(targets: restartTargets(), reason: "Mac state changed") // keeps the current delay
                }
                return decisions
            }
            displayAsleep = asleep
            if asleep {
                decisions.append(.note("display went to sleep; the session stays up"))
                // The asleep state explains the missing picture; the clock restarts on wake.
                lostAt = nil
                nextRetry = nil
                screenUnavailable = false
                // ScreenCaptureKit stops its stream by itself a moment later; stopping it now means
                // nothing encoded before the sleep arrives after the wake, and the wake restarts cleanly.
                if running != nil {
                    running = nil
                    decisions.append(.stopCapture(reason: "display asleep"))
                }
                decisions += sendStatusIfChanged()
            } else {
                decisions.append(.note("display woke"))
                sleptAt = nil
                if running == nil, wanted != nil {
                    decisions += start(targets: restartTargets(), reason: "display woke")
                } else if running != nil {
                    decisions.append(.requestKeyframe)
                }
            }
            return decisions

        case .wakeRequested:
            sleptAt = nil
            var decisions: [Decision] = [.wakeDisplay(reason: "Wake command"), .refreshStatus]
            // Wake doubles as Retry while the picture is missing: try again now, and the backoff
            // starts over (counted from when this attempt ends).
            if lostAt != nil, running == nil {
                retryDelay = timing.firstRetry
                nextRetry = now + retryDelay
                decisions.append(.note("capture retry asked for by the client"))
                decisions += start(targets: restartTargets(), reason: "client asked to retry")
            }
            return decisions

        case .sleepRequested:
            sleptAt = now
            return [.sleepDisplay, .refreshStatus]

        case .displaysChanged:
            guard wanted != nil, !displayAsleep else { return [] }
            // The wake notice just restarted it; don't do it twice.
            if let running, now - running.startedAt < timing.restartDebounce { return [] }
            return start(targets: restartTargets(), reason: "displays changed")

        case .tick:
            return tick(now: now)
        }
    }

    // MARK: Starting

    /// Asks for a start unless one is under way; a request that must not be dropped waits as
    /// `pendingIfBusy` and goes out once the current start reports back. The start replaces the
    /// running capture (the session stops it first), so from here nothing is running until the
    /// start reports back: a start whose every target fails then enters recovery like any other
    /// lost picture, instead of hiding behind a capture that is already gone. While the picture is
    /// lost, every start is a recovery attempt, whoever asked for it (the clock, the device, a
    /// display or state change, a request that waited): the next wait is counted from when it ends.
    private mutating func start(targets: [SelectDisplay], reason: String, wakesSleepingDisplay: Bool = false,
                                wakesDarkPanel: Bool = false, pendingIfBusy: SelectDisplay? = nil) -> [Decision] {
        guard wanted != nil else { return [] }
        if starting {
            if let pendingIfBusy { pendingStart = pendingIfBusy }
            return []
        }
        starting = true
        running = nil
        framedWhileStarting = false
        if lostAt != nil { retrying = true }
        return [.startCapture(StartRequest(targets: targets, reason: reason, wakesSleepingDisplay: wakesSleepingDisplay,
                                           wakesDarkPanel: wakesDarkPanel))]
    }

    /// A recovery attempt has run its course (its last target failed, or one started): the next
    /// wait (doubled by the clock's retries, reset by the device's, kept by a state or display
    /// change) is counted from now, not from when the attempt began.
    private mutating func retryAttemptEnded(now: ContinuousClock.Instant) {
        guard retrying else { return }
        retrying = false
        nextRetry = now + retryDelay
    }

    private mutating func startPendingIfAny() -> [Decision] {
        guard let pending = pendingStart else { return [] }
        pendingStart = nil
        return start(targets: [pending], reason: "device asked for a display", wakesSleepingDisplay: true)
    }

    /// The display capture was on (if displays persist), then the device's original choice.
    private func restartTargets() -> [SelectDisplay] {
        guard let wanted else { return [] }
        var targets: [SelectDisplay] = []
        // Synthetic displays are made to the viewport, so only the original request rebuilds one.
        // A virtual display given up on isn't asked for again by id either.
        if let lastDisplay, restartsByDisplayID, !(virtualDisplayAbandoned && lastDisplay.isVirtual) {
            targets.append(SelectDisplay(selection: .display(lastDisplay.id), targetFPS: wanted.targetFPS, quality: wanted.quality,
                                         preferredCodec: lastCodec ?? wanted.preferredCodec))
        }
        targets.append(effective(wanted))
        return targets
    }

    /// The device's request, without the virtual display once it's been given up on.
    private func effective(_ select: SelectDisplay) -> SelectDisplay {
        guard virtualDisplayAbandoned, select.useVirtualDisplay == true else { return select }
        var plain = select
        plain.useVirtualDisplay = false
        return plain
    }

    // MARK: A failing encoder

    /// One more encoder failed: past `encoderFailureLimit` in a row the session ends (and nothing
    /// is started again); otherwise nil.
    private mutating func encoderFailed(now: ContinuousClock.Instant) -> [Decision]? {
        encoderFailures += 1
        guard encoderFailures >= timing.encoderFailureLimit else { return nil }
        wanted = nil
        pendingStart = nil
        running = nil
        lostAt = nil
        nextRetry = nil
        return [.note("the video encoder failed \(encoderFailures) times in a row (\(lossReason)); ending the session"),
                .endSession(reason: "This Mac's video encoder stopped working.")]
    }

    /// The next encoder waits twice as long as the one before it (0.5, 1, 2, 4 s): a frame from
    /// the capture puts the picture back, but not the wait, which only `encoderWorked` resets.
    private mutating func encoderBackoff(now: ContinuousClock.Instant) -> [Decision] {
        guard wanted != nil, !displayAsleep else { return [] }
        var wait = timing.firstRetry
        for _ in 1 ..< max(1, encoderFailures) { wait = min(wait * 2, timing.maxRetry) }
        retryDelay = wait
        nextRetry = now + wait
        return [.note("the video encoder failed (\(encoderFailures) in a row): \(lossReason); a new one in \(wait.formatted(.units(allowed: [.seconds, .milliseconds])))")]
    }

    // MARK: Awake but no picture

    /// Capture is down while the device waits. A sleeping display comes back through the wake
    /// notice; anything else gets the watchdog.
    private mutating func unavailable(now: ContinuousClock.Instant) -> [Decision] {
        guard wanted != nil, running == nil else { return [] }
        let decisions = sendStatusIfChanged()
        guard !displayAsleep else { return decisions }
        if lostAt == nil {
            lostAt = now
            retryDelay = timing.firstRetry
            nextRetry = now + retryDelay
        }
        return decisions
    }

    private mutating func tick(now: ContinuousClock.Instant) -> [Decision] {
        guard wanted != nil, !displayAsleep else { return [] }
        var decisions: [Decision] = []
        // A capture that started but never sent a frame counts as failed.
        if let running, !running.hasFramed, now - running.startedAt > timing.noFrameLimit {
            self.running = nil
            lossReason = "capture started but sent no frames"
            decisions.append(.stopCapture(reason: lossReason))
            if running.display.isVirtual, !virtualDisplayAbandoned {
                silentVirtualStarts += 1
                if silentVirtualStarts >= timing.silentVirtualStartLimit {
                    virtualDisplayAbandoned = true
                    lastDisplay = nil
                    decisions.append(.abandonVirtualDisplay(reason: "\(silentVirtualStarts) starts on a virtual display sent no frames"))
                    // Straight to the main display, rather than after the backoff.
                    nextRetry = now
                }
            }
            decisions += unavailable(now: now)
        }
        guard let lostAt else { return decisions }
        let seconds = Int((now - lostAt).components.seconds)
        if now - lostAt >= timing.unavailableNotice, !screenUnavailable {
            screenUnavailable = true
            decisions.append(.note("capture unavailable for \(seconds) s: \(lossReason); telling the client"))
            decisions += sendStatusIfChanged()
        }
        guard running == nil, !starting, let nextRetry, now >= nextRetry else { return decisions }
        decisions.append(.note("capture unavailable for \(seconds) s: \(lossReason); trying again"))
        retryDelay = min(retryDelay * 2, timing.maxRetry)
        decisions += start(targets: restartTargets(), reason: "capture unavailable for \(seconds) s", wakesDarkPanel: true)
        return decisions
    }

    /// Frames are flowing again: clear the unavailable state at once.
    private mutating func recovered(now: ContinuousClock.Instant) -> [Decision] {
        guard let lostAt else { return [] }
        self.lostAt = nil
        nextRetry = nil
        var decisions: [Decision] = [.note("capture back after \((now - lostAt).formatted(.units(allowed: [.seconds, .milliseconds])))")]
        if screenUnavailable {
            screenUnavailable = false
            decisions += sendStatusIfChanged()
        }
        return decisions
    }

    /// The device hears a status only when it differs from the last one it was told.
    private mutating func sendStatusIfChanged() -> [Decision] {
        let status = currentStatus
        guard status != lastSent else { return [] }
        let unlocked = lastSent?.isScreenLocked == true && !status.isScreenLocked
        lastSent = status
        // The same app may still be listening, so the audio driver need not emit a change.
        return unlocked ? [.sendStatus(status), .refreshLiveMicStatus] : [.sendStatus(status)]
    }
}
