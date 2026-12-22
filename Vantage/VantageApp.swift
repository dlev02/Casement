import SwiftUI

@main
struct VantageApp: App {
    #if os(visionOS)
    @Environment(\.scenePhase) private var scenePhase
    #endif
    #if os(macOS)
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var appDelegate
    #elseif os(iOS)
    /// Takes a connected display's scene, so a session can show the computer there (`ExternalDisplay`).
    @UIApplicationDelegateAdaptor(ClientAppDelegate.self) private var appDelegate
    #endif

    init() {
        WhatsNewStore.captureLaunchBaseline() // before anything below saves a setting
        #if os(iOS)
        TouchModeMigration.run()
        #endif
        ClientDiagnostics.start() // the log file and MetricKit, before anything else logs
        #if os(macOS)
        // View › Enter Full Screen is Vantage's own (with ⌃⌥⌘F, which a session leaves to
        // Vantage); AppKit would add a second one. Registered before the menu bar is built.
        UserDefaults.standard.register(defaults: ["NSFullScreenMenuItemEverywhere": false])
        #endif
        #if canImport(FluidAudio)
        // Offers this device's Parakeet to dictation if its model is downloaded and on. Reads
        // the disk only: nothing is loaded or fetched here.
        OnDeviceParakeet.shared.start()
        #endif
        #if os(iOS)
        WatchBridge.shared.activate() // here, since a message from Apple Watch can launch Casement with no window
        #endif
    }

    var body: some Scene {
        #if os(macOS)
        // One device list (⌘N adds a Mac rather than a second list); every link and opened file
        // lands here rather than in a session window.
        // A separate scene ID keeps a remote app's saved window frame out of the device list.
        Window("Casement", id: MacWindowLaunch.isWindowProcess ? "paired-window" : MacRootView.sceneID) {
            if MacWindowLaunch.isWindowProcess {
                MacSingleWindow()
            } else {
                MacRootView().macWindowRoot()
            }
        }
        .defaultSize(width: MacWindowLaunch.isWindowProcess ? 660 : 880, height: MacWindowLaunch.isWindowProcess ? 380 : 580)
        // Always there at launch, even if it was closed when Vantage last quit (or the state
        // saved then can't be restored): a Mac app that opens to nothing looks broken.
        .defaultLaunchBehavior(.presented)
        .restorationBehavior(MacWindowLaunch.isWindowProcess ? .disabled : .automatic)
        .handlesExternalEvents(matching: MacWindowLaunch.isWindowProcess ? [] : ["*"])
        .commands { MacCommands() }
        #else
        WindowGroup {
            ContentView()
        }
        #if os(iOS)
        .commands { MacHostedSettingsCommand() } // Casement › Settings… when the iPad app runs on a Mac
        #endif
        #if os(visionOS)
        // The app's phase only reaches background once every window has, so an open session
        // doesn't lock just because the device list was closed.
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { AppLock.shared.appDidEnterBackground() }
        }
        #endif
        #endif

        #if os(visionOS) || os(macOS)
        WindowGroup(id: WindowSessionRequest.sceneID, for: WindowSessionRequest.self) { $request in
            SessionWindow(deviceID: request?.deviceID, window: true)
        }
        #if os(macOS)
        .defaultSize(width: 660, height: 380)
        #else
        .defaultSize(width: 660, height: 490)
        #endif
        .windowResizability(.contentMinSize)
        .restorationBehavior(.disabled)
        #if os(macOS)
        .commandsRemoved()
        .handlesExternalEvents(matching: [])
        #endif

        WindowGroup(id: SessionWindow.sceneID, for: UUID.self) { $deviceID in
            SessionWindow(deviceID: deviceID)
        }
        .defaultSize(width: 1280, height: 800)
        #if os(visionOS)
        .windowStyle(.plain) // the session draws its own glass, so the Mac's corners aren't clipped
        #endif
        .windowResizability(.contentMinSize)
        .restorationBehavior(.disabled) // reconnecting should be the user's call, not a relaunch's
        #if os(macOS)
        .commandsRemoved() // File › New Window would open a session window with no Mac in it
        .handlesExternalEvents(matching: []) // a link never opens an empty session window
        #endif
        #endif

        #if os(macOS)
        Settings {
            MacSettingsView()
        }

        Window("Casement Help", id: MacHelpWindow.sceneID) {
            MacHelpWindow()
        }
        .defaultSize(width: 560, height: 640)
        .commandsRemoved() // opened from Help › Vantage Help

        Window("What's New", id: MacWhatsNewWindow.sceneID) {
            MacWhatsNewWindow()
        }
        .defaultSize(width: 560, height: 680)
        .restorationBehavior(.disabled)
        .commandsRemoved() // opened from Help › What's New

        Window("Report a Problem", id: MacReportWindow.sceneID) {
            MacReportWindow()
        }
        .defaultSize(width: 520, height: 600)
        .restorationBehavior(.disabled)
        .commandsRemoved() // opened from Help › Report a Problem…

        Window("About Casement", id: MacAboutWindow.sceneID) {
            MacAboutWindow()
        }
        .windowResizability(.contentSize)
        .restorationBehavior(.disabled)
        .commandsRemoved() // opened from Vantage › About Vantage
        #endif
    }
}
