import CoreGraphics
import Foundation
import ScreenCaptureKit
import Synchronization
import VantageCore
import os

/// Casement Host's virtual display, shaped like the device's viewport (Virtual Display). One per
/// Mac, shared by the sessions streaming it.
///
/// The display is made by CoreGraphics' own virtual display classes, in a helper copy of Casement
/// Host (`VirtualDisplayHelper`) that owns nothing but it: stopping the helper removes the display,
/// and so does the host quitting or crashing. When this macOS lacks those classes, BetterDisplay's
/// CLI is the fallback where it's installed.
///
/// While it's up the virtual display is the main display (menu bar, Dock, new windows) and never
/// a mirror's secondary, which ScreenCaptureKit wouldn't list. A new shape is made before the old
/// display goes, so the windows on it land on the new main display rather than the built-in one.
/// The display goes away `releaseGrace` after the last session using it ends, at once when a
/// device turns Virtual Display off, and the display that was main before is main again.
actor VirtualDisplayManager {
    static let shared = VirtualDisplayManager()

    /// After the display shows the requested mode and any replaced display is gone, the window
    /// server moves windows onto it briefly before Fill Windows resizes them; capture starts after
    /// the windows have had a moment to repaint, so the device never watches the layout shift.
    static let layoutSettle: Duration = .milliseconds(500)
    /// Short pause after the new virtual display is main and the old one is offline, before
    /// asking Fill Windows to refit windows to its visible frame.
    static let preRefitSettle: Duration = .milliseconds(150)
    /// Short pause after Fill Windows runs so resized windows paint before capture starts. Skipped
    /// when it had nothing to resize.
    static let postRefitSettle: Duration = .milliseconds(200)
    /// How long to wait for the display to show the requested mode.
    static let modeLimit: Duration = .seconds(4)
    /// How long the helper may take to say which display it made.
    static let helperLimit: Duration = .seconds(3)
    /// How long ScreenCaptureKit may take to list a new display (it re-lists a second or two after
    /// a display change; a mirror guard costs another).
    static let listingLimit: Duration = .seconds(6)
    /// A device that drops out usually comes back within seconds (an app switch, a network change),
    /// so the display stays this long after the last session using it ends.
    static let releaseGrace: Duration = .seconds(60)

    private static let betterDisplayCLI = "/opt/homebrew/bin/betterdisplaycli"
    private static let betterDisplayName = "Casement Virtual"
    /// The display Casement made, readable without waiting on the actor (display lists, Fill
    /// Windows). Zero when there is none.
    private static let owned = Atomic<UInt32>(0)
    /// True while a virtual display is being created, switched to its 2× mode, made main, or
    /// swapping out an older display: Fill Windows defers screen-change notifications until the
    /// transition completes (`WindowAssist.virtualDisplayReady`), instead of refitting onto a
    /// half-configured display.
    private static let transitioning = Atomic<Bool>(false)

    /// The display is one Casement Host made.
    nonisolated static func owns(_ id: CGDirectDisplayID) -> Bool { id != 0 && owned.load(ordering: .relaxed) == id }
    nonisolated static var ownedDisplayID: CGDirectDisplayID? {
        let id = owned.load(ordering: .relaxed)
        return id == 0 ? nil : id
    }
    nonisolated static var isTransitioning: Bool { transitioning.load(ordering: .relaxed) }

    /// Whether this Mac can make a virtual display at all.
    nonisolated static var isAvailable: Bool { NativeVirtualDisplay.isSupported || hasBetterDisplay }
    private nonisolated static var hasBetterDisplay: Bool { FileManager.default.isExecutableFile(atPath: betterDisplayCLI) }

    private struct Helper {
        let process: Process
        /// Kept open for as long as the display is wanted; the helper quits when it closes.
        let input: Pipe
        let displayID: CGDirectDisplayID
        let points: VirtualDisplayGeometry.Size
        let refreshHz: Int
    }

    private let log = Log(.virtualDisplay)
    private var helper: Helper?
    /// The main display before Casement's became main, made main again when it goes.
    private var previousMain: CGDirectDisplayID?
    private var ownership = VirtualDisplayOwnership()
    /// A BetterDisplay screen was turned on for a session (the fallback), so it goes with the
    /// native display when the last session is done.
    private var betterDisplayInUse = false
    private var releaseTask: Task<Void, Never>?
    private var watchingReconfiguration = false
    private var stateObserver: (@Sendable (Bool) -> Void)?
    /// The last display change queued: changes run one at a time, each after the one before, so
    /// two requests can't start two helpers between their awaits.
    private var tail: Task<Void, Never>?

    /// Whether Casement still owns a virtual display (native `CGVirtualDisplay` or BetterDisplay
    /// fallback) with no active session holding it.
    var hasLingeringVirtualDisplay: Bool {
        ownership.isEmpty && (helper != nil || betterDisplayInUse || Self.ownedDisplayID != nil)
    }

    func setStateObserver(_ observer: @escaping @Sendable (Bool) -> Void) {
        stateObserver = observer
        observer(hasLingeringVirtualDisplay)
    }

    private func notifyStateChange() {
        stateObserver?(hasLingeringVirtualDisplay)
    }

    private func serially<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> T {
        let previous = tail
        let work = Task { () async throws -> T in
            await previous?.value
            return try await body()
        }
        tail = Task { _ = await work.result }
        return try await work.value
    }

    // MARK: Provisioning

    /// A virtual display at this size in points (already `VirtualDisplayGeometry.normalized`) at
    /// 2×, showing that mode, listed by ScreenCaptureKit, and main. The same size again returns
    /// the display at once; a smaller size of the same shape switches mode in place; anything else
    /// makes a new display. Throws when no display could be made, so the caller streams the main
    /// display instead.
    func provision(_ points: VirtualDisplayGeometry.Size, refreshHz: Int, for holder: ObjectIdentifier) async throws -> CGDirectDisplayID {
        releaseTask?.cancel()
        releaseTask = nil
        ownership.acquire(holder)
        notifyStateChange()
        return try await serially { try await self.provisionNow(points, refreshHz: refreshHz, for: holder) }
    }

    /// Keeps the virtual display held for `holder` (for example, when capture restarts by display
    /// id on Casement's own display) and cancels any pending grace-period removal.
    func retain(_ holder: ObjectIdentifier) {
        releaseTask?.cancel()
        releaseTask = nil
        ownership.acquire(holder)
        notifyStateChange()
    }

    private func provisionNow(_ points: VirtualDisplayGeometry.Size, refreshHz: Int, for holder: ObjectIdentifier) async throws -> CGDirectDisplayID {
        guard ownership.contains(holder) else { throw CancellationError() }
        let started = ContinuousClock.now
        if NativeVirtualDisplay.isSupported {
            do {
                let id = try await provisionNative(points, refreshHz: refreshHz)
                notifyStateChange()
                log.info("virtual display \(id) at \(points.description, privacy: .public) ready in \(ContinuousClock.now - started, privacy: .public)")
                return id
            } catch {
                notifyStateChange()
                log.error("native virtual display at \(points.description, privacy: .public) failed after \(ContinuousClock.now - started, privacy: .public): \(error)")
                throw error
            }
        }
        log.info("no native virtual display on this macOS (\(NativeVirtualDisplay.missing ?? "?", privacy: .public)); using BetterDisplay")
        guard Self.hasBetterDisplay else { throw VirtualDisplayError.unavailable }
        betterDisplayInUse = true
        notifyStateChange()
        let id = try await provisionBetterDisplay(points)
        notifyStateChange()
        return id
    }

    /// The session no longer streams the virtual display (it ended, or chose another display).
    /// On an explicit disconnect (`immediate == true`), the last session out removes the display
    /// right away so windows return to the Mac's screen at once; an unexpected drop or handoff
    /// keeps it for `releaseGrace` so a quick reconnect doesn't rebuild it.
    func release(_ holder: ObjectIdentifier, immediate: Bool = false) async {
        // Not only when a helper is up: a display still being made (or BetterDisplay's) has none yet.
        let outcome = ownership.release(holder, immediate: immediate)
        switch outcome {
        case .ignored, .stillHeld:
            return
        case .releaseNow(let generation):
            releaseTask?.cancel()
            releaseTask = nil
            notifyStateChange()
            log.info("session disconnected; removing the virtual display")
            _ = try? await serially { await self.removeIfUnused(forGeneration: generation) }
        case .scheduleGrace(let generation):
            releaseTask?.cancel()
            notifyStateChange()
            releaseTask = Task { [weak self] in
                do { try await Task.sleep(for: Self.releaseGrace) } catch { return }
                await self?.releaseAfterGrace(forGeneration: generation)
            }
        }
    }

    private func releaseAfterGrace(forGeneration generation: UInt64) async {
        guard ownership.shouldRemove(forGeneration: generation), !Task.isCancelled else { return }
        log.info("no session has used the virtual display for \(Self.releaseGrace, privacy: .public); removing it")
        _ = try? await serially { await self.removeIfUnused(forGeneration: generation) }
    }

    /// Safely tears down a lingering virtual display when no active session holds it.
    /// Never force-clears active holders.
    func restoreDisplayIfUnused() async {
        guard ownership.canRestoreNow else {
            log.info("keeping the virtual display: \(self.ownership.count) session(s) still use it")
            return
        }
        releaseTask?.cancel()
        releaseTask = nil
        let generation = ownership.generation
        if helper != nil || betterDisplayInUse || Self.ownedDisplayID != nil {
            _ = try? await serially { await self.removeIfUnused(forGeneration: generation) }
        } else if Self.hasBetterDisplay {
            await disconnectBetterDisplay()
        }
        notifyStateChange()
    }

    /// A device turned Virtual Display off (`restoreDisplays`): the display goes now unless another
    /// session still streams it.
    func disconnect() async {
        guard ownership.canRestoreNow else {
            log.info("keeping the virtual display: \(self.ownership.count) session(s) still use it")
            return
        }
        releaseTask?.cancel()
        releaseTask = nil
        let generation = ownership.generation
        if helper != nil || betterDisplayInUse {
            _ = try? await serially { await self.removeIfUnused(forGeneration: generation) }
        } else if Self.hasBetterDisplay {
            await disconnectBetterDisplay()
        }
        notifyStateChange()
    }

    /// Turns Casement's BetterDisplay screens off.
    private func disconnectBetterDisplay() async {
        betterDisplayInUse = false
        _ = try? await Self.runCLI(["set", "-type=VirtualScreen", "-nameLike=\(Self.betterDisplayName)", "-connected=off"])
        log.info("BetterDisplay's Casement screens turned off")
        notifyStateChange()
    }

    // MARK: Native

    /// Removes the display unless a session has started using it again meanwhile.
    private func removeIfUnused(forGeneration generation: UInt64) async {
        guard ownership.shouldRemove(forGeneration: generation) else {
            log.info("keeping the virtual display: \(self.ownership.count) session(s) still use it (generation \(self.ownership.generation))")
            return
        }
        await removeNative()
        if betterDisplayInUse { await disconnectBetterDisplay() }
        notifyStateChange()
    }

    /// How many points a live virtual display may differ from a new viewport request and still be
    /// reused in place: iOS safe-area insets wobble by 1–2 pt (which scales to ~4 pt on a phone's
    /// 640 pt floor), and rebuilding a virtual display for a 4 pt difference costs 3–4 seconds.
    static let reuseTolerance = 8

    private func provisionNative(_ points: VirtualDisplayGeometry.Size, refreshHz: Int) async throws -> CGDirectDisplayID {
        if let helper, helper.process.isRunning, Self.isOnline(helper.displayID) {
            if Self.shows(helper.displayID, points, tolerance: Self.reuseTolerance) {
                if ensureMainAndUnmirrored(helper.displayID) {
                    try await waitForListing(helper.displayID)
                }
                return helper.displayID
            }
            if let mode = Self.hiDPIMode(in: Self.displayModes(helper.displayID), points) {
                // A smaller size of the same shape (Display Size): switched in place, so windows stay.
                Self.transitioning.store(true, ordering: .relaxed)
                do {
                    var modeStatus: CGError = .success
                    try configure { modeStatus = CGConfigureDisplayWithDisplayMode($0, helper.displayID, mode, nil) }
                    guard modeStatus == .success else { throw VirtualDisplayError.configurationFailed }
                    try await waitForMode(helper.displayID, points)
                    ensureMainAndUnmirrored(helper.displayID)
                    Self.transitioning.store(false, ordering: .relaxed)
                    try await Task.sleep(for: Self.preRefitSettle)
                    if await WindowAssist.shared.virtualDisplayReady() { try await Task.sleep(for: Self.postRefitSettle) }
                    return helper.displayID
                } catch {
                    Self.transitioning.store(false, ordering: .relaxed)
                    log.error("couldn't switch virtual display \(helper.displayID) to \(points.description, privacy: .public) in place: \(error); replacing it")
                }
            }
        }

        Self.transitioning.store(true, ordering: .relaxed)
        defer { Self.transitioning.store(false, ordering: .relaxed) }

        if helper == nil { previousMain = CGMainDisplayID() }
        // CoreGraphics refuses a second virtual display with the same vendor/product/serial as a
        // live one (helper exit 70), which happens when an existing display drops its 2× mode or
        // stops being shareable and is replaced at the same shape and rate. Tear down a dead or
        // same-identity helper before starting its replacement.
        if let current = helper,
           !current.process.isRunning || !Self.isOnline(current.displayID)
               || (current.points == points && current.refreshHz == refreshHz) {
            await tearDownHelper(current)
        }

        let old = helper
        let made: Helper
        do {
            made = try await startHelper(points, refreshHz: refreshHz)
        } catch {
            // Make-before-break failed while the old helper was still up: tear it down and try once more.
            guard let old else {
                restorePreviousMain()
                throw error
            }
            log.info("retrying virtual display at \(points.description, privacy: .public) after removing display \(old.displayID)")
            await tearDownHelper(old)
            do {
                made = try await startHelper(points, refreshHz: refreshHz)
            } catch {
                restorePreviousMain()
                throw error
            }
        }
        helper = made
        do {
            try await waitForAppearance(made.displayID)
            try await waitForMode(made.displayID, points, switchingIfNeeded: true)
            ensureMainAndUnmirrored(made.displayID)
            Self.owned.store(made.displayID, ordering: .relaxed)
            watchReconfiguration()
            // Only now does the old display go: its windows move to the main display, the new one.
            // Wait for the old display to leave the online list concurrently with ScreenCaptureKit
            // listing the new one, so windows finish migrating before Fill Windows and capture run.
            if let old { stop(old) }
            async let listed: Void = waitForListing(made.displayID)
            if let old { await waitForOffline(old.displayID, limit: .milliseconds(1500)) }
            try await listed
            Self.transitioning.store(false, ordering: .relaxed)
            try await Task.sleep(for: Self.preRefitSettle)
            if await WindowAssist.shared.virtualDisplayReady() { try await Task.sleep(for: Self.postRefitSettle) }
            return made.displayID
        } catch {
            if let old { await tearDownHelper(old) }
            await tearDownHelper(made)
            restorePreviousMain()
            throw error
        }
    }

    private func startHelper(_ points: VirtualDisplayGeometry.Size, refreshHz: Int) async throws -> Helper {
        guard let executable = Bundle.main.executableURL else { throw VirtualDisplayError.unavailable }
        let process = Process()
        process.executableURL = executable
        process.arguments = [VirtualDisplayHelper.flag, String(points.width), String(points.height), String(refreshHz)]
        let input = Pipe(), output = Pipe(), errorPipe = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errorPipe
        try process.run()
        let result = await Self.readHelperLine(process: process, stdout: output.fileHandleForReading,
                                               stderr: errorPipe.fileHandleForReading, within: Self.helperLimit)
        guard let line = result.line, let id = CGDirectDisplayID(line.trimmingCharacters(in: .whitespacesAndNewlines)), id != 0 else {
            if process.isRunning { process.terminate() }
            try? input.fileHandleForWriting.close()
            let detail = result.errorText.isEmpty ? "" : ": \(result.errorText)"
            log.error("virtual display helper gave no display (status \(result.status)\(detail, privacy: .public))")
            throw VirtualDisplayError.didNotAppear
        }
        return Helper(process: process, input: input, displayID: id, points: points, refreshHz: refreshHz)
    }

    private func stop(_ helper: Helper) {
        if helper.process.isRunning { helper.process.terminate() }
        try? helper.input.fileHandleForWriting.close()
    }

    private func tearDownHelper(_ current: Helper) async {
        if helper?.displayID == current.displayID {
            helper = nil
            Self.owned.store(0, ordering: .relaxed)
        }
        stop(current)
        let started = ContinuousClock.now
        while Self.isOnline(current.displayID), ContinuousClock.now - started < .seconds(2) {
            try? await Task.sleep(for: .milliseconds(50))
        }
        log.info("virtual display \(current.displayID) removed")
    }

    private func restorePreviousMain() {
        if let previousMain, Self.isOnline(previousMain), CGMainDisplayID() != previousMain {
            makeMain(previousMain)
        }
        previousMain = nil
    }

    private func removeNative() async {
        guard ownership.isEmpty, let current = helper else { return }
        await tearDownHelper(current)
        restorePreviousMain()
    }

    // MARK: Arrangement

    /// Main, and not a mirror's secondary (ScreenCaptureKit leaves secondaries out entirely, and
    /// macOS sometimes mirrors a new display onto the built-in one a few seconds after it appears).
    /// Returns true if mirror or main arrangement changed.
    @discardableResult
    private func ensureMainAndUnmirrored(_ id: CGDirectDisplayID) -> Bool {
        var changed = false
        if CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay {
            log.info("virtual display \(id) was mirroring \(CGDisplayMirrorsDisplay(id)); unmirroring it")
            try? configure { CGConfigureDisplayMirrorOfDisplay($0, id, kCGNullDirectDisplay) }
            changed = true
        }
        if CGMainDisplayID() != id {
            makeMain(id)
            changed = true
        }
        return changed
    }

    /// Moves every display so this one's origin is (0, 0), which is what makes it main.
    private func makeMain(_ id: CGDirectDisplayID) {
        let target = CGDisplayBounds(id).origin
        let displays = Self.onlineDisplays()
        do {
            try configure { config in
                for display in displays where CGDisplayMirrorsDisplay(display) == kCGNullDirectDisplay {
                    let bounds = CGDisplayBounds(display)
                    CGConfigureDisplayOrigin(config, display, Int32(bounds.minX - target.x), Int32(bounds.minY - target.y))
                }
            }
            log.info("display \(id) is main")
        } catch {
            log.error("couldn't make display \(id) main: \(error)")
        }
    }

    /// One display transaction for this login session only, so nothing outlives a logout.
    private func configure(_ body: (CGDisplayConfigRef) -> Void) throws {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { throw VirtualDisplayError.configurationFailed }
        body(config)
        let result = CGCompleteDisplayConfiguration(config, .forSession)
        guard result == .success else { throw VirtualDisplayError.configurationFailed }
    }

    /// Hears display changes while a display is up, so a mirror macOS sets up later is undone.
    private func watchReconfiguration() {
        guard !watchingReconfiguration else { return }
        watchingReconfiguration = true
        CGDisplayRegisterReconfigurationCallback({ display, flags, _ in
            guard !flags.contains(.beginConfigurationFlag), VirtualDisplayManager.owns(display),
                  flags.contains(.mirrorFlag) else { return }
            Task { await VirtualDisplayManager.shared.mirrorChanged(display) }
        }, nil)
    }

    private func mirrorChanged(_ id: CGDirectDisplayID) {
        guard helper?.displayID == id, CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay else { return }
        ensureMainAndUnmirrored(id)
    }

    // MARK: Waiting

    private func waitForAppearance(_ id: CGDirectDisplayID) async throws {
        let started = ContinuousClock.now
        while !Self.isOnline(id) {
            guard ContinuousClock.now - started < Self.modeLimit else { throw VirtualDisplayError.didNotAppear }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Waits for the mode; when `switchingIfNeeded` is set (a freshly created portrait display
    /// often comes up in 1× and exposes its 2× twin slightly after appearing), keeps checking for
    /// the 2× mode and switching to it instead of spinning until `modeLimit`. A display that never
    /// reaches it is used as it is (logged).
    private func waitForMode(_ id: CGDirectDisplayID, _ points: VirtualDisplayGeometry.Size,
                             switchingIfNeeded: Bool = false) async throws {
        let started = ContinuousClock.now
        var lastSwitch: ContinuousClock.Instant?
        var missingSince: ContinuousClock.Instant?
        var lastSwitchError: String?
        while !Self.shows(id, points) {
            let now = ContinuousClock.now
            let modes = switchingIfNeeded || now - started >= Self.modeLimit ? Self.displayModes(id) : []
            let match = Self.hiDPIMode(in: modes, points)
            if switchingIfNeeded, match == nil, !modes.isEmpty, Self.isOnline(id) {
                missingSince = missingSince ?? now
            } else {
                missingSince = nil
            }
            let settled = missingSince.map { now - $0 >= .milliseconds(450) } ?? false
            if settled || now - started >= Self.modeLimit {
                let mode = CGDisplayCopyDisplayMode(id)
                let retina = modes.filter(Self.isHiDPI)
                func distance(_ mode: CGDisplayMode) -> Int {
                    abs(mode.width - points.width) + abs(mode.height - points.height)
                }
                let closest = retina.min { distance($0) < distance($1) }.map { "\($0.width)×\($0.height)" } ?? "none"
                let switchDetail = lastSwitchError.map { ", switch error \($0)" } ?? ""
                log.error("virtual display \(id) shows \(mode?.width ?? 0)×\(mode?.height ?? 0) pt (\(mode?.pixelWidth ?? 0) px), not \(points.description, privacy: .public) at 2× after \(String(describing: now - started), privacy: .public); \(retina.count)/\(modes.count) HiDPI, closest \(closest, privacy: .public)\(switchDetail, privacy: .public); streaming as is")
                return
            }
            if switchingIfNeeded, let match, lastSwitch.map({ now - $0 >= .milliseconds(250) }) ?? true {
                lastSwitch = now
                var modeStatus: CGError = .success
                do {
                    try configure { modeStatus = CGConfigureDisplayWithDisplayMode($0, id, match, nil) }
                    if modeStatus != .success {
                        let detail = "CGConfigureDisplayWithDisplayMode=\(modeStatus.rawValue)"
                        if detail != lastSwitchError {
                            log.error("virtual display \(id) mode switch to \(points.description, privacy: .public) returned \(detail, privacy: .public)")
                        }
                        lastSwitchError = detail
                    }
                } catch {
                    let detail = String(describing: error)
                    if detail != lastSwitchError {
                        log.error("virtual display \(id) mode switch to \(points.description, privacy: .public) failed: \(detail, privacy: .public)")
                    }
                    lastSwitchError = detail
                }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func waitForOffline(_ id: CGDirectDisplayID, limit: Duration) async {
        let started = ContinuousClock.now
        while Self.isOnline(id), ContinuousClock.now - started < limit {
            try? await Task.sleep(for: .milliseconds(30))
        }
    }

    private func waitForListing(_ id: CGDirectDisplayID) async throws {
        let started = ContinuousClock.now
        while true {
            if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
               content.displays.contains(where: { $0.displayID == id }) { return }
            let elapsed = ContinuousClock.now - started
            guard elapsed < Self.listingLimit else { throw VirtualDisplayError.notListed }
            ensureMainAndUnmirrored(id)
            try await Task.sleep(for: elapsed < .milliseconds(500) ? .milliseconds(50) : .milliseconds(150))
        }
    }

    // MARK: BetterDisplay

    /// BetterDisplay's virtual screen at this size in points with its 2× twin, shaped exactly like
    /// the viewport (`aspectWidth`/`aspectHeight` and a resolution list, both in points). Queries
    /// BetterDisplay's own identifiers instead of guessing from CoreGraphics vendor/serial numbers,
    /// so it reuses the existing virtual screen instead of creating duplicates.
    private func provisionBetterDisplay(_ points: VirtualDisplayGeometry.Size) async throws -> CGDirectDisplayID {
        let name = Self.betterDisplayName
        let existing = try await Self.betterDisplayScreen(named: name)
        if let id = existing?.directDisplayID, Self.isOnline(id), Self.shows(id, points) { return id }

        let aspect = VirtualDisplayGeometry.aspect(of: points)
        let shape = ["-aspectWidth=\(aspect.width)", "-aspectHeight=\(aspect.height)", "-useResolutionList=on",
                     "-resolutionList=\(points.width)x\(points.height)", "-virtualScreenHiDPI=on"]
        let tagID: String
        if let existingTag = existing?.tagID {
            tagID = existingTag
            _ = try await Self.runCLI(["set", "-type=VirtualScreen", "-tagID=\(tagID)"] + shape + ["-connected=on"])
        } else {
            _ = try await Self.runCLI(["create", "-type=VirtualScreen", "-virtualScreenName=\(name)"] + shape)
            guard let created = try await Self.betterDisplayScreen(named: name), let createdTag = created.tagID else {
                throw VirtualDisplayError.didNotAppear
            }
            tagID = createdTag
            _ = try await Self.runCLI(["set", "-type=VirtualScreen", "-tagID=\(tagID)", "-connected=on"])
        }
        _ = try? await Self.runCLI(["set", "-type=Display", "-nameLike=\(name)", "-resolution=\(points.width)x\(points.height)", "-hiDPI=on"])

        let started = ContinuousClock.now
        var appeared: CGDirectDisplayID?
        while ContinuousClock.now - started < Self.modeLimit {
            if let screen = try? await Self.betterDisplayScreen(named: name),
               let id = screen.directDisplayID, Self.isOnline(id) {
                appeared = id
                if Self.shows(id, points) {
                    try await Task.sleep(for: Self.layoutSettle)
                    log.info("BetterDisplay display \(id) at \(points.description, privacy: .public) after \(ContinuousClock.now - started, privacy: .public)")
                    return id
                }
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        guard let appeared else { throw VirtualDisplayError.didNotAppear }
        log.error("BetterDisplay display \(appeared) never showed \(points.description, privacy: .public); streaming it as it is")
        return appeared
    }

    /// The first BetterDisplay virtual screen matching `name`, whether connected or not.
    private static func betterDisplayScreen(named name: String) async throws -> BetterDisplayIdentifiers.Device? {
        let output = try await runCLI(["get", "-type=VirtualScreen", "-nameLike=\(name)", "-identifiers"])
        return BetterDisplayIdentifiers.parse(output).first { $0.deviceType == "VirtualScreen" }
    }

    /// The CLI hangs on arguments it doesn't like, so every call has a limit.
    @discardableResult
    private static func runCLI(_ arguments: [String], limit: Duration = .seconds(3)) async throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: betterDisplayCLI)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let reader = Task.detached { pipe.fileHandleForReading.readDataToEndOfFile() }
        let watchdog = Task.detached {
            try? await Task.sleep(for: limit)
            if process.isRunning { process.terminate() }
        }
        let output = await reader.value
        watchdog.cancel()
        process.waitUntilExit()
        if process.terminationReason == .uncaughtSignal { throw VirtualDisplayError.cliTimedOut }
        return output
    }

    // MARK: Reading displays

    /// The display shows this size in points at 2× (within `tolerance` points per axis).
    private static func shows(_ id: CGDirectDisplayID, _ points: VirtualDisplayGeometry.Size, tolerance: Int = 1) -> Bool {
        guard let mode = CGDisplayCopyDisplayMode(id) else { return false }
        return abs(mode.width - points.width) <= tolerance && abs(mode.height - points.height) <= tolerance
            && isHiDPI(mode)
    }

    private static func displayModes(_ id: CGDirectDisplayID) -> [CGDisplayMode] {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        return (CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode]) ?? []
    }

    private static func isHiDPI(_ mode: CGDisplayMode) -> Bool {
        mode.pixelWidth >= mode.width * 2 - 2
    }

    private static func hiDPIMode(in modes: [CGDisplayMode], _ points: VirtualDisplayGeometry.Size) -> CGDisplayMode? {
        modes.first { abs($0.width - points.width) <= 1 && abs($0.height - points.height) <= 1 && isHiDPI($0) }
    }

    /// In the online list (`CGDisplayIsOnline` answers -1, not 0, for a display that has gone).
    private static func isOnline(_ id: CGDirectDisplayID) -> Bool { onlineDisplays().contains(id) }

    private static func onlineDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &ids, &count)
        return Array(ids.prefix(Int(count)))
    }

    /// The first line the helper writes, or its exit status and stderr if it exits without writing
    /// one (or times out). The read and exit wait run on a detached thread, never on the actor.
    private static func readHelperLine(process: Process, stdout: FileHandle, stderr: FileHandle,
                                       within limit: Duration) async -> (line: String?, status: Int32, errorText: String) {
        let answered = Once()
        return await withCheckedContinuation { continuation in
            let answer: @Sendable ((String?, Int32, String)) -> Void = { value in
                if answered.claim() { continuation.resume(returning: value) }
            }
            Thread.detachNewThread {
                var data = Data()
                while let chunk = try? stdout.read(upToCount: 1), let byte = chunk.first, byte != UInt8(ascii: "\n") {
                    data.append(byte)
                }
                if !data.isEmpty, let line = String(data: data, encoding: .utf8) {
                    answer((line, 0, ""))
                    return
                }
                process.waitUntilExit()
                let errData = (try? stderr.readToEnd()) ?? Data()
                let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                answer((nil, process.terminationStatus, errText))
            }
            Task.detached {
                try? await Task.sleep(for: limit)
                answer((nil, -1, "timed out"))
            }
        }
    }
}

/// True for the first caller only.
private nonisolated final class Once: Sendable {
    private let done = Mutex(false)
    func claim() -> Bool {
        done.withLock { done in
            defer { done = true }
            return !done
        }
    }
}

enum VirtualDisplayError: Error {
    case unavailable
    case cliTimedOut
    case didNotAppear
    case notListed
    case configurationFailed
}
