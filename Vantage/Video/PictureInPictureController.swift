import CoreMedia
import Foundation
import Observation
import os
import VantageCore
#if os(iOS)
import AVKit
import UIKit
#endif

/// Manages Picture in Picture (iOS/iPadOS) for one screen session, with an explicit lifecycle
/// state machine, bounded transition timeouts, generation-checked callbacks, and independent
/// `AudioSessionCoordinator` ownership.
///
/// The AVKit adapter is compiled only on iOS/iPadOS so macOS, visionOS, and root package tests
/// share and exercise the exact same state machine.
@MainActor
@Observable
final class PictureInPictureController {
    nonisolated enum State: Equatable, Sendable {
        case inline
        case starting
        case active
        case stopping
    }

    nonisolated struct Eligibility: Equatable, Sendable {
        var isEnabled = true
        var isConnected = false
        var isInputOnly = false
        var isWindowSession = false
        var isUsingExternalDisplay = false
        var hasPicture = false
        var isAppLocked = false

        var isEligibleForSession: Bool {
            isConnected && !isInputOnly && !isWindowSession && !isUsingExternalDisplay && hasPicture && !isAppLocked
        }

        var canAutoStart: Bool {
            isEnabled && isEligibleForSession
        }
    }

    static var deviceSupportsPiP: Bool {
        #if os(iOS)
        AVPictureInPictureController.isPictureInPictureSupported()
        #else
        false
        #endif
    }

    private let log = Log(.video)

    private(set) var state: State = .inline
    private(set) var eligibility = Eligibility()
    private(set) var isPaused = false
    private(set) var isSupported: Bool
    private(set) var holdsAudioSessionClaim = false

    var isEligibleForSession: Bool { isSupported && eligibility.isEligibleForSession }
    var canStartAutomaticPiP: Bool { isSupported && eligibility.canAutoStart }
    var isActiveOrStarting: Bool { state == .starting || state == .active }
    var isActive: Bool { state == .active }

    /// Maximum time allowed in `.starting` or `.stopping` before resetting to `.inline`.
    var transitionTimeout: Duration = .seconds(5)

    // Lifecycle hooks wired by `ScreenSessionModel`.
    var onWillStart: (() -> Void)?
    var onDidStart: (() -> Void)?
    var onFailedToStart: (() -> Void)?
    var onDidStop: (() -> Void)?
    var onNeedsKeyframe: (() -> Void)?
    /// Fired when AVKit changes PiP's paused state (`true` = paused, `false` = resumed).
    var onPlaybackPausedChanged: ((Bool) -> Void)?
    /// Returns whether the inline session UI can be restored (true while still running).
    var onRestoreUI: (() -> Bool)?
    /// Updates the coordinator claim when PiP eligibility or active state changes.
    var onAudioClaimChanged: ((Bool) -> Void)?

    /// Test/driver hooks replacing the AVKit controller outside iOS or in unit tests.
    var startHandler: (() -> Bool)?
    var stopHandler: (() -> Void)?
    var playbackStateChangedHandler: (() -> Void)?
    var eligibilityChangedHandler: ((Bool) -> Void)?

    @ObservationIgnored private var transitionGeneration: UInt64 = 0
    @ObservationIgnored private var transitionTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var pendingStopOnDidStart = false
    @ObservationIgnored private var returnCheck: Task<Void, Never>?
    @ObservationIgnored private var staysFloatingUntilLeave = false
    @ObservationIgnored private var restoreGeneration: UInt64 = 0
    @ObservationIgnored private var pendingRestoreCompletion: ((Bool) -> Void)?
    @ObservationIgnored private var pendingRestoreResult = false
    @ObservationIgnored private var lastPlaybackLive = false
    @ObservationIgnored private var lastPlaybackPaused = false
    @ObservationIgnored private var isInvalidated = false

    #if os(iOS)
    @ObservationIgnored private weak var displayLayer: AVSampleBufferDisplayLayer?
    @ObservationIgnored private var pipController: AVPictureInPictureController?
    @ObservationIgnored private var delegateProxy: PiPDelegateProxy?
    @ObservationIgnored private var protectedDataObserver: (any NSObjectProtocol)?
    #endif

    init(isSupported: Bool = PictureInPictureController.deviceSupportsPiP) {
        self.isSupported = isSupported
        #if !os(macOS)
        self.onAudioClaimChanged = { active in
            AudioSessionCoordinator.shared.setClaim(.pictureInPicture, active: active)
        }
        #endif
        #if os(iOS)
        observeProtectedData()
        #endif
    }

    isolated deinit {
        transitionTimeoutTask?.cancel()
        returnCheck?.cancel()
        finishPendingRestore(restored: false)
        #if os(iOS)
        if let protectedDataObserver {
            NotificationCenter.default.removeObserver(protectedDataObserver)
        }
        #endif
    }

    #if os(iOS)
    /// Attaches the session's `AVSampleBufferDisplayLayer` once so the AVKit controller is created
    /// lazily on the first eligible picture and retained for the session lifetime.
    func attach(displayLayer: AVSampleBufferDisplayLayer) {
        self.displayLayer = displayLayer
        ensureControllerIfReady()
    }
    #endif

    /// Recomputes eligibility, updates `canStartPictureInPictureAutomaticallyFromInline`, keeps
    /// the `.pictureInPicture` audio claim in sync, and stops PiP immediately if the session stops
    /// being eligible (disconnect, App Lock, external display, etc.).
    func updateEligibility(_ next: Eligibility) {
        guard !isInvalidated else { return }
        let previous = eligibility
        eligibility = next

        #if os(iOS)
        ensureControllerIfReady()
        #endif

        let canAutoStart = isSupported && next.canAutoStart
        if previous.canAutoStart != next.canAutoStart {
            #if os(iOS)
            pipController?.canStartPictureInPictureAutomaticallyFromInline = canAutoStart
            #endif
            eligibilityChangedHandler?(canAutoStart)
        }

        // Stop PiP immediately when locked, disconnected, switched to external display, etc.
        if state != .inline && !next.isEligibleForSession {
            let reason = next.isAppLocked ? "app locked"
                : !next.isConnected ? "disconnected"
                : next.isUsingExternalDisplay ? "external display"
                : "session ineligible"
            stop(reason: reason)
        }

        if !next.isConnected && isPaused {
            isPaused = false
        }

        updateAudioClaim()
        notifyPlaybackStateIfNeeded()
    }

    /// Manually starts PiP from the session panel.
    @discardableResult
    func start() -> Bool {
        guard !isInvalidated, isEligibleForSession, state == .inline else { return false }
        returnCheck?.cancel()
        returnCheck = nil
        pendingStopOnDidStart = false
        staysFloatingUntilLeave = true
        isPaused = false
        // Claim the audio session before asking AVKit to start so the session is ready even when
        // automatic PiP is turned off in Settings.
        setAudioClaim(true)
        let generation = beginTransition(to: .starting)
        log.info("PiP start requested (gen \(generation, privacy: .public))")

        #if os(iOS)
        ensureControllerIfReady()
        guard let pipController else {
            if let startHandler {
                guard startHandler() else {
                    failStart(generation: generation, reason: "start handler returned false")
                    return false
                }
                return true
            }
            failStart(generation: generation, reason: "controller unavailable")
            return false
        }
        guard pipController.isPictureInPicturePossible else {
            failStart(generation: generation, reason: "PiP not possible right now")
            return false
        }
        onNeedsKeyframe?()
        pipController.startPictureInPicture()
        return true
        #else
        guard let startHandler else {
            failStart(generation: generation, reason: "unsupported platform")
            return false
        }
        guard startHandler() else {
            failStart(generation: generation, reason: "start handler returned false")
            return false
        }
        onNeedsKeyframe?()
        return true
        #endif
    }

    /// Stops PiP if starting or active. Idempotent when already inline or stopping.
    func stop(reason: String) {
        guard state == .starting || state == .active else { return }
        if state == .starting {
            pendingStopOnDidStart = true
        }
        let generation = beginTransition(to: .stopping)
        log.info("PiP stop requested (\(reason, privacy: .public), gen \(generation, privacy: .public))")
        #if os(iOS)
        if let pipController, pipController.isPictureInPictureActive {
            pipController.stopPictureInPicture()
        } else if let stopHandler {
            stopHandler()
        } else {
            completeStop(generation: generation)
        }
        #else
        if let stopHandler {
            stopHandler()
        } else {
            completeStop(generation: generation)
        }
        #endif
    }

    /// How long after coming back to look again (`returnedToApp(fromBackground:)`): longer than
    /// AVKit's own closing animation (about 0.55 s), so a working stop isn't requested twice.
    var returnCheckDelay: Duration = .seconds(1)

    /// Casement came to the front: end PiP so the full session isn't left empty behind the
    /// floating window. Manual PiP started from the session panel stays floating across incidental
    /// activations (like Control Center) until the person leaves Casement and comes back. Because
    /// iOS can ignore a stop while the app is still animating open, returns from the background
    /// check once more after `returnCheckDelay`.
    func returnedToApp(fromBackground: Bool) {
        guard !isInvalidated else { return }
        guard fromBackground || !staysFloatingUntilLeave else { return }
        stop(reason: "back in the app")
        returnCheck?.cancel()
        returnCheck = nil
        guard fromBackground else { return }
        #if os(iOS)
        let shouldRecheck = state != .inline || eligibility.canAutoStart || (pipController?.isPictureInPictureActive ?? false)
        #else
        let shouldRecheck = state != .inline || eligibility.canAutoStart
        #endif
        guard shouldRecheck else { return }
        let delay = returnCheckDelay
        returnCheck = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !self.isInvalidated else { return }
            self.returnCheck = nil
            if self.isActiveOrStarting {
                self.stop(reason: "still floating back in the app")
                return
            }
            #if os(iOS)
            if let pipController = self.pipController, pipController.isPictureInPictureActive {
                self.log.info("PiP still floating back in the app; stopping again")
                pipController.stopPictureInPicture()
            }
            #endif
        }
    }

    /// Casement went to the background, where the picture should float until the person returns.
    func leftApp() {
        returnCheck?.cancel()
        returnCheck = nil
        staysFloatingUntilLeave = false
    }

    /// Tears down AVKit and releases the audio-session claim when the session ends or disappears.
    func invalidate() {
        guard !isInvalidated else { return }
        isInvalidated = true
        leftApp()
        transitionTimeoutTask?.cancel()
        transitionTimeoutTask = nil
        transitionGeneration &+= 1
        finishPendingRestore(restored: false)
        let wasActive = state != .inline
        state = .inline
        isPaused = false
        #if os(iOS)
        if let pipController {
            pipController.canStartPictureInPictureAutomaticallyFromInline = false
            if pipController.isPictureInPictureActive {
                pipController.stopPictureInPicture()
            }
            pipController.delegate = nil
        }
        pipController = nil
        delegateProxy = nil
        displayLayer = nil
        if let protectedDataObserver {
            NotificationCenter.default.removeObserver(protectedDataObserver)
            self.protectedDataObserver = nil
        }
        #endif
        setAudioClaim(false)
        if wasActive {
            onDidStop?()
        }
    }

    // MARK: Delegate / state transitions

    func handleWillStart() {
        guard !isInvalidated, eligibility.isEligibleForSession else {
            log.info("PiP willStart ignored while ineligible; stopping")
            pendingStopOnDidStart = true
            if state == .inline { _ = beginTransition(to: .starting) }
            stop(reason: "ineligible during willStart")
            return
        }
        guard state == .inline || state == .starting else { return }
        pendingStopOnDidStart = false
        let generation = beginTransition(to: .starting)
        isPaused = false
        setAudioClaim(true)
        log.info("PiP will start (gen \(generation, privacy: .public))")
        notifyPlaybackStateIfNeeded()
        onNeedsKeyframe?()
        onWillStart?()
    }

    func handleDidStart() {
        guard !isInvalidated else {
            #if os(iOS)
            pipController?.stopPictureInPicture()
            #endif
            return
        }
        if pendingStopOnDidStart || state != .starting || !eligibility.isEligibleForSession {
            pendingStopOnDidStart = false
            log.info("PiP didStart arrived after stop/timeout/ineligible; compensating stop")
            #if os(iOS)
            if let pipController {
                pipController.stopPictureInPicture()
            } else {
                stopHandler?()
            }
            #else
            stopHandler?()
            #endif
            if state != .inline {
                completeStop(generation: transitionGeneration)
            }
            return
        }
        transitionTimeoutTask?.cancel()
        transitionTimeoutTask = nil
        transitionGeneration &+= 1
        state = .active
        log.info("PiP active")
        notifyPlaybackStateIfNeeded()
        onDidStart?()
    }

    func handleFailedToStart(_ error: any Error) {
        guard !isInvalidated else { return }
        log.error("PiP failed to start: \(error.localizedDescription, privacy: .public)")
        guard state == .starting || state == .inline else { return }
        failStart(generation: transitionGeneration, reason: error.localizedDescription)
    }

    func handleWillStop() {
        guard !isInvalidated, state == .active || state == .starting else { return }
        _ = beginTransition(to: .stopping)
        log.info("PiP will stop")
    }

    func handleDidStop() {
        guard !isInvalidated else { return }
        guard state != .inline else {
            // A start called off before AVKit finished it: only now is the picture back inline.
            onDidStop?()
            return
        }
        completeStop(generation: transitionGeneration)
    }

    /// Invoked when AVKit asks to bring the inline UI back. Never dismisses the session cover;
    /// always invokes `completion` exactly once.
    func handleRestoreUI(completion: @escaping (Bool) -> Void) {
        finishPendingRestore(restored: false)
        restoreGeneration &+= 1
        let generation = restoreGeneration
        var called = false
        let once: (Bool) -> Void = { restored in
            guard !called else { return }
            called = true
            completion(restored)
        }
        pendingRestoreCompletion = once
        let restorable = !isInvalidated && (onRestoreUI?() ?? eligibility.isConnected)
        pendingRestoreResult = restorable
        if restorable {
            onNeedsKeyframe?()
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.restoreGeneration == generation else { return }
            self.finishPendingRestore(restored: restorable)
        }
    }

    // MARK: Sample-buffer playback delegate surface

    var playbackTimeRange: CMTimeRange {
        eligibility.isConnected && !isInvalidated
            ? CMTimeRange(start: .zero, duration: .positiveInfinity)
            : .invalid
    }

    var isPlaybackPaused: Bool {
        !eligibility.isConnected || !eligibility.hasPicture || isInvalidated || isPaused
    }

    func handleSetPlaying(_ playing: Bool) {
        let nextPaused = !playing
        guard nextPaused != isPaused else { return }
        isPaused = nextPaused
        log.info("PiP playback \(playing ? "resumed" : "paused", privacy: .public)")
        if playing && eligibility.isConnected {
            onNeedsKeyframe?()
        }
        onPlaybackPausedChanged?(nextPaused)
        notifyPlaybackStateIfNeeded()
    }

    // MARK: Private helpers

    private func beginTransition(to target: State) -> UInt64 {
        transitionTimeoutTask?.cancel()
        transitionGeneration &+= 1
        let generation = transitionGeneration
        state = target
        let timeout = transitionTimeout
        transitionTimeoutTask = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            guard let self, self.transitionGeneration == generation else { return }
            self.handleTransitionTimeout(for: target, generation: generation)
        }
        return generation
    }

    private func handleTransitionTimeout(for target: State, generation: UInt64) {
        transitionTimeoutTask = nil
        guard state == target, transitionGeneration == generation else { return }
        switch target {
        case .starting:
            log.error("PiP start timed out (gen \(generation, privacy: .public))")
            pendingStopOnDidStart = true
            failStart(generation: generation, reason: "timeout")
        case .stopping:
            log.error("PiP stop timed out (gen \(generation, privacy: .public))")
            completeStop(generation: generation)
        case .inline, .active:
            break
        }
    }

    private func failStart(generation: UInt64, reason: String) {
        guard generation == transitionGeneration else { return }
        transitionTimeoutTask?.cancel()
        transitionTimeoutTask = nil
        returnCheck?.cancel()
        returnCheck = nil
        staysFloatingUntilLeave = false
        transitionGeneration &+= 1
        state = .inline
        isPaused = false
        updateAudioClaim()
        notifyPlaybackStateIfNeeded()
        log.info("PiP returned to inline after failed start (\(reason, privacy: .public))")
        onFailedToStart?()
    }

    private func completeStop(generation: UInt64) {
        guard generation == transitionGeneration else { return }
        transitionTimeoutTask?.cancel()
        transitionTimeoutTask = nil
        returnCheck?.cancel()
        returnCheck = nil
        staysFloatingUntilLeave = false
        transitionGeneration &+= 1
        state = .inline
        isPaused = false
        finishPendingRestore(restored: nil)
        updateAudioClaim()
        notifyPlaybackStateIfNeeded()
        log.info("PiP stopped (inline)")
        onDidStop?()
    }

    private func finishPendingRestore(restored: Bool?) {
        guard let completion = pendingRestoreCompletion else { return }
        let result = restored ?? pendingRestoreResult
        pendingRestoreCompletion = nil
        pendingRestoreResult = false
        completion(result)
    }

    private func updateAudioClaim() {
        let shouldHold = !isInvalidated && isSupported && (eligibility.canAutoStart || state != .inline)
        setAudioClaim(shouldHold)
    }

    private func setAudioClaim(_ active: Bool) {
        guard active != holdsAudioSessionClaim else { return }
        holdsAudioSessionClaim = active
        onAudioClaimChanged?(active)
    }

    private func notifyPlaybackStateIfNeeded() {
        let live = eligibility.isConnected && eligibility.hasPicture && !isInvalidated
        let paused = isPlaybackPaused
        guard live != lastPlaybackLive || paused != lastPlaybackPaused else { return }
        lastPlaybackLive = live
        lastPlaybackPaused = paused
        #if os(iOS)
        pipController?.invalidatePlaybackState()
        #endif
        playbackStateChangedHandler?()
    }

    #if os(iOS)
    private func ensureControllerIfReady() {
        guard pipController == nil, isSupported, eligibility.isEligibleForSession, let displayLayer else { return }
        let proxy = PiPDelegateProxy(owner: self)
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayLayer,
            playbackDelegate: proxy
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = proxy
        controller.requiresLinearPlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = eligibility.canAutoStart
        self.delegateProxy = proxy
        self.pipController = controller
        lastPlaybackLive = eligibility.isConnected && eligibility.hasPicture
        lastPlaybackPaused = isPlaybackPaused
        controller.invalidatePlaybackState()
        log.info("PiP controller ready (auto-start: \(eligibility.canAutoStart, privacy: .public))")
    }

    private func observeProtectedData() {
        protectedDataObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stop(reason: "protected data unavailable")
            }
        }
    }
    #endif
}

#if os(iOS)
@MainActor
private final class PiPDelegateProxy: NSObject, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    private weak var owner: PictureInPictureController?

    init(owner: PictureInPictureController) {
        self.owner = owner
    }

    // MARK: AVPictureInPictureControllerDelegate

    func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        owner?.handleWillStart()
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        owner?.handleDidStart()
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                      failedToStartPictureInPictureWithError error: any Error) {
        owner?.handleFailedToStart(error)
    }

    func pictureInPictureControllerWillStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        owner?.handleWillStop()
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        owner?.handleDidStop()
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                      restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        guard let owner else {
            completionHandler(false)
            return
        }
        owner.handleRestoreUI(completion: completionHandler)
    }

    // MARK: AVPictureInPictureSampleBufferPlaybackDelegate

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {
        owner?.handleSetPlaying(playing)
    }

    func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        owner?.playbackTimeRange ?? .invalid
    }

    func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        owner?.isPlaybackPaused ?? true
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                      didTransitionToRenderSize newRenderSize: CMVideoDimensions) {
        // Deliberately ignore PiP window size changes: never resize the Mac's virtual display.
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                      skipByInterval skipInterval: CMTime,
                                      completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}
#endif
