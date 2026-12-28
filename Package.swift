// swift-tools-version: 6.2
import PackageDescription

// Mac-only observers use the live WindowServer. The SwiftPM checks exercise their rules in isolation.
let windowObservers = ["StageManagerPreferences.swift", "PromptWatch.swift"]

// Host-independent client regression tests; the shipping apps remain Xcode targets.
let package = Package(
    name: "VantageChecks",
    platforms: [.macOS(.v26)],
    dependencies: [.package(path: "Packages/VantageCore")],
    targets: [
        // Run the core suite against the same build the client and host tests use.
        .testTarget(name: "VantageCoreTests", dependencies: [.product(name: "VantageCore", package: "VantageCore")],
                    path: "Packages/VantageCore/Tests/VantageCoreTests"),
        .target(name: "VantageShared", path: "Shared",
                exclude: ["ConnectToRecentMacIntent.swift", "ConnectWidgetView.swift", "MacEntity.swift",
                          "MacAppIcon.swift", "PinnedMacAppEntity.swift", "WatchBridgeProtocol.swift"],
                sources: ["DeviceCatalog.swift", "MacAppIconArtwork.swift", "PinnedAppsCatalog.swift"]),
        .target(name: "VantageClientLogic", dependencies: [.product(name: "VantageCore", package: "VantageCore"), "VantageShared"],
                path: "Vantage", exclude: ["Assets.xcassets", "en.lproj", "ContentView.swift", "VantageApp.swift", "UI",
                    "Input/RemoteInteractionView.swift", "Mac/MacWindowLaunch.swift",
                    "Model/DeviceStore.swift", "Net/TailscaleReachability.swift"],
                sources: ["Net/ClientSession.swift", "Net/NetworkPathWatch.swift", "Net/LocalDiscovery.swift", "Model/SavedDevice.swift", "Model/ControlStripLayout.swift", "Model/SessionPreferences.swift", "Net/HostAvailability.swift", "Input/InputController.swift", "Input/FingerTouches.swift", "Input/TrafficLightsHitTest.swift", "Input/PointerMapping.swift", "Input/ViewportPan.swift", "Model/Haptic.swift", "Input/CharacterKeyMap.swift", "Input/SoftwareKeyboardBuffer.swift", "Net/TailscaleAPI.swift", "Model/ClientOptions.swift", "Model/CloudSync.swift", "Model/DeviceSecrets.swift", "Model/DeviceMerge.swift", "Model/Dictation.swift", "Model/DictationHistory.swift", "Model/HostShortcut.swift", "Model/HostNoun.swift", "Input/KeyRemap.swift", "Input/KeyboardModifiers.swift", "Input/OptionTabCommand.swift", "Input/TrackpadSwipe.swift", "Input/MouseButtons.swift", "Input/TopEdgeReveal.swift", "Model/ConnectionDetails.swift", "Model/LastScreenStore.swift", "Model/ComputerCover.swift", "Model/LastScreenRecorder.swift", "Net/ConnectionCheck.swift", "Model/RemoteApps.swift", "Model/TextFocusKeyboard.swift", "Model/FirstRun.swift", "Model/WhatsNew.swift", "Input/PointerPreferences.swift", "Net/PrivateAddressTest.swift", "Model/PairingLinkInbox.swift", "Model/AgentActivity.swift", "Net/AccountPairingItems.swift", "Model/CustomShortcut.swift", "Dictation/AudioResampler.swift",
                    "Audio/OpusDecoder.swift", "Audio/AudioJitterBuffer.swift", "Transfer/FileTransferController.swift", "Transfer/SharedFileInbox.swift",
                    "Transfer/FileLink.swift", "Transfer/FileTransferCenter.swift",
                    "Model/LocalDevice.swift", "Model/ClipboardSync.swift", "Model/LastSharedCopy.swift", "Audio/MacAudioPlayer.swift", "Audio/AudioSessionCoordinator.swift",
                    "Input/KeyTranslator.swift", "Input/KeyCapturePolicy.swift", "Input/ScrollTranslator.swift",
                    // The screen session model and what it drives (the picture, dictation, Type Password).
                    "Model/ScreenSessionModel.swift", "Model/TypePassword.swift", "Model/PasswordConfirmation.swift", "Model/OwnSystemPrompt.swift", "Model/StripActions.swift", "Video/VideoStreamView.swift", "Video/PictureCheck.swift", "Video/DisplayFrameRate.swift", "Video/PictureInPictureController.swift",
                    "Dictation/DictationController.swift", "Dictation/DictationRecording.swift", "Dictation/LiveMicController.swift", "Dictation/LiveTranscriber.swift", "Dictation/MicrophoneCapture.swift",
                    "Net/ScreenSharingPassword.swift", "Net/ScreenSharingLogIn.swift", "Model/LogInOffer.swift", "Mac/ThisMac.swift", "Model/SessionHandoff.swift", "Model/ConnectingStages.swift",
                    "Model/PromptLoupe.swift", "Model/PinnedAppsStore.swift"],
                swiftSettings: [.defaultIsolation(MainActor.self)]),
        // The Mac host's session (`HostSession`) with the synthetic stand-ins it runs on in tests
        // (`SyntheticHostEnvironment`: pretend display, test pattern, chime), its encoder and
        // adaptive controller, and dictation clip buffering. Nothing here touches ScreenCaptureKit,
        // the Keychain, launch options or a real display, so loopback tests can drive the same
        // session code the app ships.
        .target(name: "VantageHostSession", dependencies: [.product(name: "VantageCore", package: "VantageCore")],
                path: "VantageHost", exclude: ["en.lproj", "Assets.xcassets", "CasementHost.icon", "Info.plist", "VantageHost.entitlements",
                          "VantageHost-VirtualHID.entitlements", "Engine/MacWindowSession.swift", "Input/WindowInputTarget.swift"]
                    + windowObservers.map { "System/" + $0 },
                sources: ["Engine/HostSession.swift", "Engine/HostSessionStats.swift", "Engine/ScreenHandoff.swift", "Engine/HostEnvironment.swift", "Engine/SyntheticHostEnvironment.swift", "Engine/SyntheticApps.swift", "Engine/CaptureLifecycle.swift", "Engine/VideoPacer.swift",
                          "Engine/SyntheticFrameSource.swift", "Engine/SyntheticWindowSession.swift",
                          "Engine/FrameSource.swift", "Engine/MonotonicClock.swift", "Engine/WindowSession.swift",
                          "Engine/VideoEncoder.swift", "Engine/AdaptiveController.swift", "Engine/StillFrameEncoder.swift",
                          "Engine/AudioSource.swift", "Engine/SyntheticAudioSource.swift", "Engine/AudioEncoder.swift",
                          "Dictation/DictationClip.swift", "Audio/LiveMicRingBuffer.swift", "Sharing/GuestSecurity.swift",
                          "Audio/VirtualMicManager.swift", "Audio/VirtualMicMonitor.swift"]),
        // Host dictation (WAV, MacWhisper `mw` and SpeechAnalyzer runners).
        .target(name: "VantageHostDictation", dependencies: [.product(name: "VantageCore", package: "VantageCore")],
                path: "VantageHost/Dictation", sources: ["HostTranscriber.swift", "WAVFile.swift"]),
        // Host keyboard sequencing and scroll momentum: the events the injector posts.
        .target(name: "VantageHostInput", dependencies: [.product(name: "VantageCore", package: "VantageCore")],
                path: "VantageHost/Input", exclude: ["WindowInputTarget.swift"], sources: ["KeyboardSequencer.swift", "ScrollMomentum.swift", "HIDKeyboardReport.swift", "TouchTimestampMapper.swift"]),
        .testTarget(name: "ClientSessionTests", dependencies: ["VantageClientLogic", "VantageHostSession", "VantageShared", .product(name: "VantageCore", package: "VantageCore")],
                    path: "Tests/ClientSessionTests"),
        // The Mac host's session over loopback with synthetic adapters: handshake, stream start,
        // display sleep and wake, a missing picture.
        .testTarget(name: "HostSessionTests", dependencies: ["VantageHostSession", .product(name: "VantageCore", package: "VantageCore")],
                    path: "Tests/HostSessionTests"),
        // Fill Windows' and text focus's rules: which windows, filling once, putting back.
        .target(name: "VantageHostWindows", path: "VantageHost/System", exclude: windowObservers, sources: ["WindowRules.swift"]),
        .testTarget(name: "HostWindowTests", dependencies: ["VantageHostWindows"], path: "Tests/HostWindowTests"),
        // The virtual display's shape: the device's exact aspect, the 2× floor, the mode list.
        .target(name: "VantageHostDisplays", path: "VantageHost/System", exclude: windowObservers, sources: ["VirtualDisplayGeometry.swift", "VirtualDisplayOwnership.swift"]),
        .testTarget(name: "HostDisplayTests", dependencies: ["VantageHostDisplays"], path: "Tests/HostDisplayTests"),
        .testTarget(name: "HostInputTests", dependencies: ["VantageHostInput", .product(name: "VantageCore", package: "VantageCore")],
                    path: "Tests/HostInputTests"),
        .testTarget(name: "HostDictationTests", dependencies: ["VantageHostDictation", "VantageHostSession", .product(name: "VantageCore", package: "VantageCore")],
                    path: "Tests/HostDictationTests"),
        // What the host does when files arrive (settings, batching, auto-open safety, wording).
        .target(name: "VantageHostFiles", path: "VantageHost/Transfer",
                exclude: ["FileArrivals.swift", "HostFileStore.swift", "HostNotifications.swift", "HostTransfer.swift"],
                sources: ["FileArrival.swift"], swiftSettings: [.defaultIsolation(MainActor.self)]),
        .testTarget(name: "HostFileArrivalTests", dependencies: ["VantageHostFiles"], path: "Tests/HostFileArrivalTests"),
        // When the host checks for and installs updates, and how the Updates row words each state.
        .target(name: "VantageHostUpdates", path: "VantageHost/Updates", sources: ["UpdatePolicy.swift", "UpdateRow.swift"]),
        .testTarget(name: "HostUpdateTests", dependencies: ["VantageHostUpdates"], path: "Tests/HostUpdateTests"),
        // The host's pasteboard bridge (change polling, applying the client's clipboard).
        .target(name: "VantageHostClipboard", dependencies: [.product(name: "VantageCore", package: "VantageCore")],
                path: "VantageHost/System", exclude: windowObservers, sources: ["ClipboardBridge.swift"]),
        .testTarget(name: "HostClipboardTests", dependencies: ["VantageHostClipboard", .product(name: "VantageCore", package: "VantageCore")],
                    path: "Tests/HostClipboardTests"),
        // The setup window's sizing: SwiftUI content that grows must not send AppKit round in circles.
        .target(name: "VantageHostWindowSizing", path: "VantageHost/UI", sources: ["ContentSizedWindow.swift"],
                swiftSettings: [.defaultIsolation(MainActor.self)]),
        .testTarget(name: "HostWindowSizingTests", dependencies: ["VantageHostWindowSizing"], path: "Tests/HostWindowSizingTests"),
        // Agents: the local MCP endpoint's security gate and both protocol eras, the policy that
        // keeps agents out of security UI, the hub (pause, approvals, the lease), the tool runner,
        // the log and reports, and the pretend desktop a synthetic host gives agents. Nothing here
        // touches the real screen, input, Keychain or network.
        .target(name: "VantageHostAgents", dependencies: [.product(name: "VantageCore", package: "VantageCore")],
                path: "VantageHost/Agents",
                sources: ["MCPTypes.swift", "HTTPMessage.swift", "MCPEndpoint.swift", "AgentRecord.swift", "AgentDesktop.swift",
                          "AgentKeys.swift", "AgentPolicy.swift", "AgentTools.swift", "AgentHub.swift", "AgentRunner.swift",
                          "AgentLog.swift", "AgentReports.swift", "SyntheticAgentDesktop.swift"]),
        .testTarget(name: "HostAgentsTests", dependencies: ["VantageHostAgents", .product(name: "VantageCore", package: "VantageCore")],
                    path: "Tests/HostAgentsTests")
    ]
)
