import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit
import Synchronization
import VantageCore
import os

/// The real Mac behind a `HostSession`: ScreenCaptureKit displays and capture, a virtual display
/// (`VirtualDisplayManager`), the power assertion and `pmset`, the lock monitor, virtual HID and CGEvent input, the
/// pasteboard, the Mac's sound, the curtain, dictation engines and the Tailscale CLI.
nonisolated enum MacHostEnvironment {
    static func make(hostName: String, platform: HostPlatform, allowsSelfCurtain: Bool,
                     fileDestination: @escaping @Sendable () -> FileDestination, captureFailsFor: Duration?) -> HostEnvironment {
        HostEnvironment(hostName: hostName, platform: platform, model: MacModel.marketingName,
                        screen: MacScreen(),
                        screenRecordingGranted: { ScreenCapture.preflightPermission() },
                        accessibilityGranted: { InputInjector.hasPermission() },
                        makePower: { MacPower() },
                        makeStatusMonitor: { LockMonitor() },
                        makeInputSink: { frame, clientOnThisComputer in
                            #if DEBUG
                            InputEventLog.startIfRequested()
                            #endif
                            return InputInjector(displayFrame: frame, allowsVirtualHID: !clientOnThisComputer,
                                                 allowsTouch: takesTouch(clientOnThisComputer: clientOnThisComputer))
                        },
                        takesTouch: { takesTouch(clientOnThisComputer: $0) },
                        makeClipboard: { ClipboardBridge() },
                        audio: MacAudio(), curtain: MacCurtain(allowsSelfCurtain: allowsSelfCurtain),
                        dictation: MacDictation(), peers: TailscalePeers(),
                        fileDestination: fileDestination, resumeFolder: { ResumeFolders.shared.folder(for: $0) },
                        captureFailsFor: captureFailsFor, clock: SystemHostClock(),
                        naturalScroll: { naturalScrollSetting }, apps: MacApps(), windows: MacWindowAssist(),
                        makeWindowSession: { MacWindowSession() },
                        openSiri: { Task { @MainActor in openSiri() } },
                        openSearch: { openSearch() },
                        liveMic: VirtualMicOutput.shared)
    }

    /// Dedicated Spotlight/Search control (`HostCommand.openSearch`): presses Spotlight's own
    /// configured shortcut when enabled, else opens/toggles Raycast if running (even when another
    /// launcher such as Skydive owns ⌘Space), else falls back to ⌘Space.
    private static func openSearch() -> HostSearchAction {
        switch SearchShortcut.dedicatedSearchAction() {
        case .openRaycast:
            if let url = URL(string: SearchShortcut.raycastURL) {
                Task { @MainActor in RaycastToggle.press(opening: url) }
            }
            return .handled
        case .pressChord(let keyCode, let modifiers):
            return .pressChord(keyCode: keyCode, modifiers: modifiers)
        }
    }

    /// Fingers as real touches: only where a touchscreen can be made (macOS 27 and the virtual HID
    /// entitlement), not when input is held to CGEvents (`--input-path cgevent`), and not for a
    /// device on this same Mac unless a DEBUG test asks (`--touch-test`): its touches would land
    /// on the desktop it is shown on.
    static func takesTouch(clientOnThisComputer: Bool) -> Bool {
        guard InputPathChoice.current != .cgEvent, VirtualTouchscreen.isAvailable else { return false }
        #if DEBUG
        if clientOnThisComputer { return HostOptions.shared.touchTest }
        #endif
        return !clientOnThisComputer
    }

    /// Siri's launcher app (`com.apple.siri.launcher`, a background app): opening it starts Siri
    /// listening, as the Siri key or the menu bar's Siri item does, whatever keyboard shortcut is
    /// set (or none). With Siri turned off, macOS itself offers to turn it on.
    nonisolated static let siriLauncher = URL(fileURLWithPath: "/System/Applications/Siri.app")

    @MainActor private static func openSiri() {
        let started = ContinuousClock.now
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: siriLauncher, configuration: configuration) { _, error in
            let log = Log(.session)
            let elapsed = ContinuousClock.now - started
            let millis = elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000
            if let error {
                log.error("open Siri: \(error.localizedDescription, privacy: .public) after \(millis) ms")
            } else {
                log.info("open Siri: started after \(millis) ms")
            }
        }
    }

    /// System Settings → Trackpad/Mouse → Natural Scrolling, a global default that's absent while
    /// it's on (the factory setting).
    static var naturalScrollSetting: Bool {
        UserDefaults.standard.object(forKey: "com.apple.swipescrolldirection") as? Bool ?? true
    }
}

/// ScreenCaptureKit's displays, with a virtual display fitted to the viewport when asked for.
nonisolated final class MacScreen: HostScreen, Sendable {
    private static let log = Log(.session)

    private struct ResolvedSnapshot: @unchecked Sendable {
        let displayID: CGDirectDisplayID
        let content: SCShareableContent
        let curtainWindowIDs: [CGWindowID]
    }

    /// One-shot `SCShareableContent` snapshots passed from `resolve(_:for:)` to the immediately
    /// following `makeCapture(..., holder:)` for the same session and display. Never cached across
    /// time or shared between sessions.
    private let pendingSnapshots = Mutex<[ObjectIdentifier: ResolvedSnapshot]>([:])

    var canRestartByDisplayID: Bool { true }
    var canManageVirtualDisplay: Bool { VirtualDisplayManager.isAvailable }

    func displays() async throws -> [DisplayInfo] {
        try await DisplayEnumerator.shareableDisplays().map(\.info)
    }

    private func recordSnapshot(_ content: SCShareableContent, displayID: CGDirectDisplayID, curtainWindowIDs: [CGWindowID], for holder: ObjectIdentifier) {
        pendingSnapshots.withLock {
            $0[holder] = ResolvedSnapshot(displayID: displayID, content: content, curtainWindowIDs: curtainWindowIDs)
        }
    }

    private func takeSnapshot(for holder: ObjectIdentifier, displayID: CGDirectDisplayID) -> ScreenCapture.InitialContent? {
        guard let snapshot = pendingSnapshots.withLock({ $0.removeValue(forKey: holder) }),
              snapshot.displayID == displayID else {
            return nil
        }
        return ScreenCapture.InitialContent(content: snapshot.content, curtainWindowIDs: snapshot.curtainWindowIDs)
    }

    func resolve(_ select: SelectDisplay, for holder: ObjectIdentifier) async throws -> DisplayInfo {
        pendingSnapshots.withLock { _ = $0.removeValue(forKey: holder) }
        var snapshot = try await DisplayEnumerator.shareableSnapshot()
        var curtainAtSnapshot = CurtainWindows.current
        var all = snapshot.displays
        var mainID = CGMainDisplayID()
        if all.isEmpty { Self.log.error("ScreenCaptureKit lists no displays (main \(mainID), asleep \(DisplayPower.isAsleep()))") }
        let manager = VirtualDisplayManager.shared
        switch select.selection {
        case .display(let id):
            guard let match = all.first(where: { $0.info.id == id }) else {
                // Keep a virtual display held while a restart falls through to its viewport target.
                if !VirtualDisplayManager.owns(id) { await manager.release(holder) }
                throw CaptureError.displayNotFound
            }
            if VirtualDisplayManager.owns(id) {
                await manager.retain(holder)
            } else {
                await manager.release(holder)
            }
            recordSnapshot(snapshot.content, displayID: match.info.id, curtainWindowIDs: curtainAtSnapshot, for: holder)
            return match.info
        case .fitViewport(let viewport):
            // Only provision a virtual display when the client asked for one. The default path
            // must never wait on one: it costs the whole connect time.
            if select.useVirtualDisplay == true {
                // The viewport's own shape, at least `shortSideFloor` points on its short side so
                // macOS gives it a 2× mode (a phone, Larger Text).
                let wanted = VirtualDisplayGeometry.normalized(pointWidth: viewport.widthPoints, pointHeight: viewport.heightPoints)
                // A physical display that already matches (one the person set up by hand) is used
                // as it is.
                if let existing = all.first(where: { !$0.info.isBuiltIn && !VirtualDisplayManager.owns($0.info.id)
                    && $0.info.pointWidth == wanted.width && $0.info.pointHeight == wanted.height }) {
                    Self.log.info("using existing display \(existing.info.id) that already matches the viewport")
                    await manager.release(holder)
                    recordSnapshot(snapshot.content, displayID: existing.info.id, curtainWindowIDs: curtainAtSnapshot, for: holder)
                    return existing.info
                }
                if VirtualDisplayManager.isAvailable {
                    let started = MonotonicClock.nanos()
                    let refresh = VirtualDisplayGeometry.refreshHz(forTargetFPS: select.targetFPS)
                    let virtualID = try? await manager.provision(wanted, refreshHz: refresh, for: holder)
                    // Provisioning can change the display list even when it fails (tearing down a
                    // broken helper, restoring the main display), so re-read before picking one.
                    if let refreshed = try? await DisplayEnumerator.shareableSnapshot() {
                        snapshot = refreshed
                        curtainAtSnapshot = CurtainWindows.current
                        all = refreshed.displays
                    }
                    mainID = CGMainDisplayID()
                    if let virtualID, let match = all.first(where: { $0.info.id == virtualID }) {
                        recordSnapshot(snapshot.content, displayID: match.info.id, curtainWindowIDs: curtainAtSnapshot, for: holder)
                        return match.info
                    }
                    Self.log.error("virtual display unavailable after \((MonotonicClock.nanos() - started) / 1_000_000) ms; using the main display")
                } else {
                    Self.log.info("virtual display requested but this Mac can't make one; using the main display")
                }
            }
            // Casement's own display is never the fallback when another display is shareable: it's
            // about to go (it may still be main while Virtual Display turns off).
            let candidates = all.filter { !VirtualDisplayManager.owns($0.info.id) }
            if let match = candidates.first(where: { $0.info.id == mainID }) ?? candidates.first(where: { $0.info.isBuiltIn }) ?? candidates.first {
                await manager.release(holder)
                recordSnapshot(snapshot.content, displayID: match.info.id, curtainWindowIDs: curtainAtSnapshot, for: holder)
                return match.info
            }
            if let match = all.first {
                if VirtualDisplayManager.owns(match.info.id) {
                    await manager.retain(holder)
                } else {
                    await manager.release(holder)
                }
                recordSnapshot(snapshot.content, displayID: match.info.id, curtainWindowIDs: curtainAtSnapshot, for: holder)
                return match.info
            }
            await manager.release(holder)
            throw CaptureError.displayNotFound
        }
    }

    func makeCapture(for display: DisplayInfo, fps: Int, excludingClientOnThisComputer: Bool) -> any FrameSource {
        makeCapture(for: display, fps: fps, excludingClientOnThisComputer: excludingClientOnThisComputer, initialContent: nil)
    }

    func makeCapture(for display: DisplayInfo, fps: Int, excludingClientOnThisComputer: Bool, holder: ObjectIdentifier) -> any FrameSource {
        let initial = takeSnapshot(for: holder, displayID: display.id)
        return makeCapture(for: display, fps: fps, excludingClientOnThisComputer: excludingClientOnThisComputer, initialContent: initial)
    }

    private func makeCapture(for display: DisplayInfo, fps: Int, excludingClientOnThisComputer: Bool,
                             initialContent: ScreenCapture.InitialContent?) -> any FrameSource {
        // A client on this same Mac (loopback, DEBUG builds only) is left out of the picture, or
        // its window would show itself showing itself.
        var excluded: [String] = []
        #if DEBUG
        if excludingClientOnThisComputer { excluded = AudioCapture.clientBundleIDs }
        #endif
        return ScreenCapture(displayID: display.id, pixelWidth: display.pixelWidth, pixelHeight: display.pixelHeight, fps: fps,
                             excludingBundleIDs: excluded, initialContent: initialContent)
    }

    func restoreDisplays() async {
        await VirtualDisplayManager.shared.disconnect()
    }

    func sessionEnded(_ holder: ObjectIdentifier) async {
        pendingSnapshots.withLock { _ = $0.removeValue(forKey: holder) }
        await VirtualDisplayManager.shared.release(holder, immediate: false)
    }

    func sessionEnded(_ holder: ObjectIdentifier, immediate: Bool) async {
        pendingSnapshots.withLock { _ = $0.removeValue(forKey: holder) }
        await VirtualDisplayManager.shared.release(holder, immediate: immediate)
    }
}

/// The session's power assertion, `IOPMAssertionDeclareUserActivity`, `pmset displaysleepnow`
/// and `SACLockScreenImmediate`.
nonisolated final class MacPower: HostPowerControl {
    private let manager = PowerManager()

    func keepAwake() { manager.begin() }
    func releaseKeepAwake() { manager.end() }
    func noteWindowInput() {
        manager.wakeDisplay(reason: "window input", minimumInterval: .seconds(5), onlyIfAwake: true)
    }

    @discardableResult
    func wakeDisplay(reason: String, minimumInterval: Duration) -> Bool {
        manager.wakeDisplay(reason: reason, minimumInterval: minimumInterval)
    }

    func sleepDisplay() { HostCommandRunner.sleepDisplay() }
    func lockScreen() { HostCommandRunner.lockScreen() }
    var isDisplayAsleep: Bool { DisplayPower.isAsleep() }
    var panel: (isOff: Bool, text: String) { DisplayPower.panelDescription() }
}

extension LockMonitor: HostStatusMonitor {}
extension InputInjector: InputSink {}
extension ClipboardBridge: HostClipboard {}

nonisolated struct MacAudio: HostAudio {
    func makeSource() -> any AudioSource { AudioCapture() }
    func message(for error: any Error) -> String { AudioCapture.message(for: error) }
}

/// `ScreenCurtain.shared`, plus the rule that a client on this same Mac can't raise it (it could
/// never get the Mac back) unless DEBUG `--allow-self-curtain` says so.
nonisolated struct MacCurtain: HostCurtain {
    let allowsSelfCurtain: Bool

    func adopt(_ holder: ObjectIdentifier, notify: @escaping @Sendable (CurtainStatus) -> Void) async -> Bool {
        await ScreenCurtain.shared.adopt(holder, notify: notify)
    }

    func set(_ wanted: Bool, for holder: ObjectIdentifier, fromThisComputer: Bool,
             notify: @escaping @Sendable (CurtainStatus) -> Void) async -> String? {
        if wanted, fromThisComputer, !allowsSelfCurtain { return "Curtain can't cover the Mac you're using it from." }
        return await ScreenCurtain.shared.set(wanted, for: holder, notify: notify)
    }

    func sessionEnded(_ holder: ObjectIdentifier) async {
        await ScreenCurtain.shared.sessionEnded(holder)
    }
}

nonisolated struct MacDictation: DictationService {
    func availableEngines() async -> [DictationEngineID] { await HostTranscriber.availableEngines() }

    func transcribe(samples: Data, requested: DictationEngineID?, language: String?) async -> DictationOutcome {
        do {
            let output = try await HostTranscriber.live().transcribe(samples: samples, requested: requested, language: language)
            return .text(output.text, engine: output.engine)
        } catch {
            return .failed(error.message)
        }
    }
}

nonisolated struct TailscalePeers: PeerDirectory {
    func userName(ofPeer address: String) -> String? { TailscaleCLI.whois(addr: address) }
    func deviceName(ofPeer host: String) -> String? { TailscaleCLI.deviceName(host: host) }
}
