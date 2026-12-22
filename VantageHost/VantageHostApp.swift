import AppKit
import SwiftUI
import os
import VantageCore

@main
enum HostEntry {
    static func main() {
        // First of all: the virtual display's helper must create its display before anything in
        // the process looks at displays (VirtualDisplayHelper).
        VirtualDisplayHelper.runIfAsked()
        // `--launch-check` (release builds too): quit at once. macOS kills an app whose
        // entitlements its provisioning profile doesn't grant before it gets here, so an exit
        // code of 0 says this build will launch (scripts/make-mac-release.sh).
        if CommandLine.arguments.contains("--launch-check") { exit(0) }
        #if DEBUG
        if CommandLine.arguments.contains("--account-pairing-keychain-check") { exit(AccountPairingHost.keychainCheck()) }
        TouchExperiment.runIfAsked()
        #endif
        CurtainGuard.runIfAsked()
        HostDiagnostics.start() // the log file and MetricKit, before anything else logs
        VantageHostApp.main()
    }
}

struct VantageHostApp: App {
    @NSApplicationDelegateAdaptor(HostAppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            HostMenuView(controller: delegate.controller)
        } label: {
            // A progress ring joins the icon while files move (and VoiceOver hears how far along).
            let controller = delegate.controller
            Image(nsImage: StatusItemIcon.image(for: controller.status, activity: StatusItemIcon.Activity(controller.transfers)))
                .accessibilityLabel("Casement Host")
                .accessibilityValue(StatusItemIcon.accessibilityValue(status: controller.status, transfers: controller.transfers))
        }
        .menuBarExtraStyle(.window)

        Settings {
            HostSettingsView(controller: delegate.controller)
        }
    }
}

/// Starts the host runtime as soon as the process launches (the menu popover may never open).
@MainActor
final class HostAppDelegate: NSObject, NSApplicationDelegate {
    let controller = HostController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        controller.start()
        HostNotifications.shared.install()
        if !HostOptions.shared.syntheticCapture { VirtualMicOutput.shared.monitor.recoverAfterLaunch() }
        ParakeetModel.shared.start() // Warms the built-in engine only if the user turned it on.
        HostUpdater.shared.start(controller: controller)
        HostDiagnostics.runLaunchRequests(controller: controller)
        if HostOptions.shared.allowPairingAgainAtLaunch { controller.allowPairingAgain() }
        if HostOptions.shared.fixedPairingCode != nil || HostOptions.shared.showPairingCodeAtLaunch {
            controller.generatePairingCode()
        }
        // A permission turned off later brings the setup window back to put it right.
        controller.onRequiredPermissionLost = { [weak self] in
            guard let self, !HostOptions.shared.syntheticCapture else { return }
            HostSetup.shared.show(self.controller)
        }
        if HostOptions.shared.openSetup {
            HostSetup.shared.show(controller, preview: true)
        } else if !HostOptions.shared.syntheticCapture {
            // Test hosts (synthetic capture) never need the screen or input, so they skip it.
            HostSetup.shared.showIfNeeded(controller)
        }
        #if DEBUG
        switch HostOptions.shared.appearance {
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        default: break
        }
        if HostOptions.shared.openSettingsTab != nil { openSettingsWindowForTesting() }
        if !HostOptions.shared.previewArrival.isEmpty { previewArrivalForTesting() }
        if HostOptions.shared.openMenu { openMenuWindowForTesting() }
        if let seconds = HostOptions.shared.exitAfterSeconds {
            // A scripted test host quits by itself instead of being left running.
            Log(.controller)
                .info("--exit-after: quitting in \(seconds, privacy: .public) s")
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { NSApp.terminate(nil) }
        }
        #endif
    }

    #if DEBUG
    private var settingsWindow: NSWindow?
    private var menuWindow: NSWindow?

    /// `--open-menu`: the popover's content in a plain window, for when the item is hidden.
    private func openMenuWindowForTesting() {
        // On glass, like the real menu bar window, over whatever is behind it.
        let root = VStack(spacing: 12) {
            HostMenuView(controller: controller)
                .glassEffect(.regular, in: .rect(cornerRadius: 24))
            StatusIconPreview(controller: controller)
                .glassEffect(.regular, in: .rect(cornerRadius: 16))
        }
        .padding(16)
        let window = NSWindow(contentViewController: NSHostingController(rootView: root))
        window.title = "Casement Host Menu"
        window.styleMask.insert(.fullSizeContentView)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isMovableByWindowBackground = true
        window.makeKeyAndOrderFront(nil)
        menuWindow = window
        if let path = HostOptions.shared.menuShot {
            Task { [weak self] in
                while let view = self?.menuWindow?.contentView {
                    try? await Task.sleep(for: .seconds(2))
                    guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                }
            }
        }
    }

    /// `--open-settings <tab>`: a menu-bar app can't be told to open its Settings scene from the
    /// command line, so host the same view in a plain window for screenshots.
    private func openSettingsWindowForTesting() {
        let window = NSWindow(contentViewController: NSHostingController(rootView: HostSettingsView(controller: controller)))
        window.title = "Casement Host Settings"
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        settingsWindow = window
    }

    /// `--preview-arrival <paths>`: the on-screen notice for those files, until it's closed.
    private func previewArrivalForTesting() {
        let files = HostOptions.shared.previewArrival.map { URL(fileURLWithPath: $0) }
        let folder = files[0].deletingLastPathComponent()
        let summary = ArrivalSummary(files: files, devices: ["Alex's iPad Pro"],
                                     folderName: FileManager.default.displayName(atPath: folder.path(percentEncoded: false)),
                                     isDownloads: false)
        ArrivalNotice.shared.show(summary, files: files, lingers: true)
    }
    #endif

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let systemReason = RestartGuard.systemQuitReason()
        guard controller.hasConnectedClients else { return .terminateNow }
        // Devices hear why before the connection closes: after a plain quit (or an update's
        // relaunch) the Mac stays logged in, so they don't offer Log In for it.
        let goingAway: HostGoingAway = switch systemReason {
        case .restart?: .restarting
        case .shutDown?: .shuttingDown
        case .logOut?: .loggingOut
        case nil: .quitting
        }
        let sessions = controller.sessionsToSayGoodbyeTo
        // AppKit answers `terminateLater` in a modal loop that runs no main-actor work, so the
        // goodbye goes off it and the answer comes back through the run loop in that mode.
        let quitAfterGoodbye = {
            Task.detached {
                await HostController.sayGoingAway(goingAway, to: sessions)
                RunLoop.main.perform(inModes: [.common, .modalPanel]) {
                    MainActor.assumeIsolated { NSApp.reply(toApplicationShouldTerminate: true) }
                }
                CFRunLoopWakeUp(CFRunLoopGetMain())
            }
        }
        guard let reason = systemReason, RestartGuard.isEnabled, !controller.safeRestartStaged else {
            quitAfterGoodbye()
            return .terminateLater
        }
        // Answer later so loginwindow waits for the prompt instead of timing the restart out.
        let fileVaultOn = controller.readiness?.fileVaultOn
        let canRestartSafely = controller.readiness?.authRestartSupported == true
        DispatchQueue.main.async {
            let proceed = RestartGuard.confirm(reason, fileVaultOn: fileVaultOn, canRestartSafely: canRestartSafely)
            guard proceed else { return sender.reply(toApplicationShouldTerminate: false) }
            quitAfterGoodbye()
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        ScreenCurtain.shared.hostWillQuit()
        if !HostOptions.shared.syntheticCapture { VirtualMicOutput.shared.monitor.hostWillQuit() }
        GuestSharing.shared.stop()
        controller.stop()
    }
}

#if DEBUG
/// `--open-menu`: the menu bar icon as it is right now, at menu bar size and enlarged, with what
/// VoiceOver says about it.
private struct StatusIconPreview: View {
    let controller: HostController

    var body: some View {
        let icon = StatusItemIcon.image(for: controller.status, activity: StatusItemIcon.Activity(controller.transfers))
        HStack(spacing: 16) {
            Image(nsImage: icon).renderingMode(.template)
            Image(nsImage: icon).renderingMode(.template).resizable().interpolation(.high)
                .frame(width: icon.size.width * 4, height: icon.size.height * 4)
            Text(StatusItemIcon.accessibilityValue(status: controller.status, transfers: controller.transfers))
                .font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(width: 320)
    }
}
#endif
