import Foundation
import Testing
@testable import VantageCore

/// Wire vectors shared with the Windows host's C# library (`WindowsHost/tests/Vantage.Protocol.Tests/GoldenVectorTests.cs`
/// defines the same messages under the same names). Each side writes its frames to
/// `WindowsHost/tests/golden/<side>/<name>.frame` when `VANTAGE_WRITE_GOLDEN=1`, and always decodes
/// the other side's: JSON must mean the same key for key and value for value, binary must match
/// byte for byte. A change to a message that breaks the other side fails here first.
@Suite struct WireGoldenVectorTests {
    static let id = UUID(uuidString: "E621E1F8-C36C-495A-93FC-0C247A3E6E5F")!
    static let key32 = Data((1...32).map { UInt8($0) })
    static let signature64 = Data((0..<64).map { UInt8(255 - $0) })
    static let token = Data((0..<32).map { UInt8(($0 * 7) & 0xFF) })
    static let display = DisplayInfo(id: 1, name: "DELL U2723QE", pixelWidth: 3840, pixelHeight: 2160, pointWidth: 2560, pointHeight: 1440,
                                     scale: 1.5, originX: -3840, originY: 0, isMain: true, isBuiltIn: false, isVirtual: false, refreshRate: 59.94)

    /// Keep in step with the C# list.
    static let vectors: [(String, Message)] = [
        ("hello", .hello(Hello(clientName: "iPad", deviceModel: "iPad16,6", appVersion: "1.0", clientPublicKey: key32,
                               supportedCodecs: [.hevc, .h264], maxDecodeWidth: 4096, maxDecodeHeight: 2304,
                               viewport: Viewport(widthPoints: 1210, heightPoints: 834, scale: 2),
                               features: ClientFeatures(dictation: true, macAudio: true, fileTransfer: true)))),
        ("helloFilesOnly", .hello(Hello(clientName: "iPad", deviceModel: "iPad16,6", appVersion: "1.0", clientPublicKey: key32,
                                        supportedCodecs: [], maxDecodeWidth: 0, maxDecodeHeight: 0, viewport: nil, isReadinessProbe: false,
                                        features: ClientFeatures(fileTransfer: true, filesOnly: true)))),
        ("helloProbe", .hello(Hello(clientName: "Casement availability", deviceModel: "client", appVersion: "1.0", clientPublicKey: key32,
                                    supportedCodecs: [.hevc, .h264], maxDecodeWidth: 0, maxDecodeHeight: 0, viewport: nil, isReadinessProbe: true,
                                    clientNonce: token))),
        ("challenge", .challenge(Challenge(hostName: "DESK-PC", hostVersion: "1.0", hostPublicKey: key32, nonce: token, isPaired: false,
                                           peerTailnetName: "you@example.com", hostPlatform: .windows))),
        ("challengeSigned", .challenge(Challenge(hostName: "DESK-PC", hostVersion: "1.0", hostPublicKey: key32, nonce: token, isPaired: true,
                                                 hostPlatform: .windows, hostSignature: signature64))),
        ("helloKeyShare", .hello(Hello(clientName: "iPad", deviceModel: "iPad16,6", appVersion: "1.0", clientPublicKey: key32,
                                       supportedCodecs: [], maxDecodeWidth: 0, maxDecodeHeight: 0, viewport: nil,
                                       features: ClientFeatures(dictation: true, inputOnly: true), clientNonce: token, clientKeyShare: key32))),
        ("challengeKeyShare", .challenge(Challenge(hostName: "Studio", hostVersion: "1.0", hostPublicKey: key32, nonce: token, isPaired: true,
                                                   hostPlatform: .macOS, hostSignature: signature64, hostKeyShare: token))),
        ("authenticate", .authenticate(Authenticate(signature: signature64, pairingCode: "024680"))),
        ("helloPairingLink", .hello(Hello(clientName: "iPhone", deviceModel: "iPhone18,1", appVersion: "1.0", clientPublicKey: key32,
                                          supportedCodecs: [.hevc, .h264], maxDecodeWidth: 4096, maxDecodeHeight: 2304, viewport: nil,
                                          clientNonce: token, clientKeyShare: key32, pairingLink: token.prefix(8)))),
        ("authenticatePairingProof", .authenticate(Authenticate(signature: signature64, pairingProof: token))),
        ("authenticateSelectDisplay", .authenticate(Authenticate(signature: signature64, selectDisplay: SelectDisplay(
            selection: .fitViewport(Viewport(widthPoints: 1210, heightPoints: 834, scale: 2)), targetFPS: 60, quality: .auto,
            preferredCodec: .hevc, useVirtualDisplay: true)))),
        ("authResultDisplaySelected", .authResult(AuthResult(status: .ok, displaySelected: true))),
        ("authResultInputOnly", .authResult(AuthResult(status: .ok,
                                                       capabilities: HostCapabilities(codecs: [], canManageVirtualDisplay: false, clipboard: true, maxFPS: 0,
                                                                                      platform: .macOS, inputOnlySessions: true, stylus: true)))),
        ("authResultStreamPause", .authResult(AuthResult(status: .ok,
                                                         capabilities: HostCapabilities(codecs: [.hevc], canManageVirtualDisplay: false, clipboard: true, maxFPS: 120,
                                                                                        platform: .macOS, streamPause: true)))),
        ("authResultTouch", .authResult(AuthResult(status: .ok,
                                                   capabilities: HostCapabilities(codecs: [.hevc], canManageVirtualDisplay: false, clipboard: true, maxFPS: 120,
                                                                                  platform: .macOS, stylus: true, touch: true)))),
        ("authResultSiri", .authResult(AuthResult(status: .ok,
                                                  capabilities: HostCapabilities(codecs: [.hevc], canManageVirtualDisplay: false, clipboard: true, maxFPS: 120,
                                                                                 platform: .macOS, siri: true)))),
        ("authResultSearch", .authResult(AuthResult(status: .ok,
                                                    capabilities: HostCapabilities(codecs: [.hevc], canManageVirtualDisplay: false, clipboard: true, maxFPS: 120,
                                                                                   platform: .macOS, search: true)))),
        ("authResultOk", .authResult(AuthResult(status: .ok, sessionToken: token, displays: [display],
                                                capabilities: HostCapabilities(codecs: [.h264], canManageVirtualDisplay: false, clipboard: true, maxFPS: 60,
                                                                               fileTransfer: true, filesOnlySessions: true, platform: .windows,
                                                                               naturalScroll: false, canControlAdminApps: false)))),
        ("authResultPairing", .authResult(AuthResult(status: .pairingRequired, message: "Enter the pairing code shown on the PC"))),
        ("authResultProbe", .authResult(AuthResult(status: .ok, readiness: HostReadiness(screenRecordingGranted: true, accessibilityGranted: true)))),
        ("authResultProbeModel", .authResult(AuthResult(status: .ok, readiness: HostReadiness(screenRecordingGranted: true, accessibilityGranted: false),
                                                        hostModel: "MacBook Pro (14-inch, Nov 2023)"))),
        ("displayList", .displayList(DisplayList(displays: [display]))),
        ("selectDisplayFit", .selectDisplay(SelectDisplay(selection: .fitViewport(Viewport(widthPoints: 1210, heightPoints: 834, scale: 2)),
                                                          targetFPS: 60, quality: .auto, preferredCodec: .hevc, useVirtualDisplay: false))),
        ("selectDisplayId", .selectDisplay(SelectDisplay(selection: .display(3), targetFPS: 30, quality: .text))),
        ("streamConfig", .streamConfig(StreamConfig(display: display, codec: .h264, fps: 60, bitrateKbps: 39_813))),
        ("streamWindow", .streamConfig(StreamConfig(display: display, codec: .hevc, fps: 60, bitrateKbps: 12_000,
                                                    windowControl: true, windowResize: false))),
        ("viewportChanged", .viewportChanged(ViewportChanged(viewport: Viewport(widthPoints: 1366, heightPoints: 1024, scale: 2)))),
        ("qualityFeedback", .qualityFeedback(QualityFeedback(rttMillis: 12.5, decodeMillis: 3.25, framesReceived: 15, framesDropped: 1,
                                                             queueDepth: 0, bytesReceived: 9_007_199_254_740_993, windowSeconds: 0.25))),
        ("requestKeyframe", .requestKeyframe),
        ("curtainRequest", .curtainRequest(CurtainRequest(enabled: true))),
        ("curtainStatus", .curtainStatus(CurtainStatus(isUp: false, unavailable: "Casement Host can't do this."))),
        ("streamPause", .streamPause(StreamPause(paused: true))),
        ("appCommandActivate", .appCommand(AppCommand(action: .activate, pid: 4242, bundleID: "com.apple.Safari"))),
        ("appCommandIcons", .appCommand(AppCommand(action: .icons, iconIDs: ["3f2a9c01b7e4d5a6", "0011223344556677"]))),
        ("windowOptions", .windowOptions(WindowOptions(fillWindows: true, reportTextFocus: false))),
        ("windowOptionsHideCursor", .windowOptions(WindowOptions(showsCursor: false))),
        ("windowOptionsReportButtons", .windowOptions(WindowOptions(reportWindowButtons: true))),
        ("authResultWindowButtons", .authResult(AuthResult(status: .ok,
                                                           capabilities: HostCapabilities(codecs: [.hevc], canManageVirtualDisplay: false, clipboard: true, maxFPS: 120,
                                                                                          platform: .macOS, windowButtons: true)))),
        ("authResultFocus", .authResult(AuthResult(status: .ok, capabilities: HostCapabilities(
            codecs: [.hevc], canManageVirtualDisplay: false, clipboard: true, maxFPS: 120,
            platform: .macOS, promptFocus: true, appMode: true)))),
        ("appCommandOpen", .appCommand(AppCommand(action: .open, bundleID: "com.apple.Safari"))),
        ("appCommandIconSize", .appCommand(AppCommand(action: .icons, bundleID: "com.apple.Safari", pixels: 512))),
        ("windowOptionsFocus", .windowOptions(WindowOptions(ignoreStageManager: true, focusedAppBundleID: "com.apple.Safari", reportPromptFocus: true))),
        ("promptFocus", .promptFocus(PromptFocusSnapshot(displayID: 1, revision: 4, prompts: [
            PromptTarget(id: "opaque", x: 0.25, y: 0.125, width: 0.5, height: 0.25, acceptsPassword: true),
        ]))),
        ("promptFocusClear", .promptFocus(PromptFocusSnapshot(displayID: 1, revision: 5, prompts: []))),
        ("appFocus", .appFocus(AppFocusSnapshot(displayID: 1, bundleID: "com.apple.Safari", state: .ready,
                                               x: 0, y: 0.025, width: 1, height: 0.975, menuBarHeight: 25))),
        ("appFocusLaunching", .appFocus(AppFocusSnapshot(displayID: 1, bundleID: "com.apple.Safari", state: .launching))),
        ("windowButtons", .windowButtons(WindowButtonsSnapshot(displayID: 1, revision: 7, windows: [
            WindowButtonCluster(token: "a1b2c3d4e5f60708", buttons: [
                WindowButton(kind: .close, x: 0.01, y: 0.02, width: 0.01, height: 0.015, enabled: true),
                WindowButton(kind: .minimize, x: 0.025, y: 0.02, width: 0.01, height: 0.015, enabled: false),
                WindowButton(kind: .zoom, x: 0.04, y: 0.02, width: 0.01, height: 0.015, enabled: true, isFullScreen: true),
            ]),
        ]))),
        ("windowButtonAction", .windowButtonAction(WindowButtonAction(token: "a1b2c3d4e5f60708", revision: 7, displayID: 1, button: .close))),
        ("helloWindow", .hello(Hello(clientName: "iPad", deviceModel: "iPad16,6", appVersion: "1.0", clientPublicKey: key32,
                                     supportedCodecs: [.hevc], maxDecodeWidth: 4096, maxDecodeHeight: 2304, viewport: nil,
                                     features: ClientFeatures(windowSharing: true), clientNonce: token))),
        ("challengeWindow", .challenge(Challenge(hostName: "Studio", hostVersion: "1.0", hostPublicKey: key32, nonce: token, isPaired: true,
                                                hostPlatform: .macOS, hostSignature: signature64, windowSharing: true))),
        ("authResultWindow", .authResult(AuthResult(status: .ok,
            capabilities: HostCapabilities(codecs: [.hevc], canManageVirtualDisplay: false, clipboard: true, maxFPS: 120,
                                           platform: .macOS, windowSharing: true)))),
        ("windowList", .windowList(WindowList(windows: [SharedWindow(id: id, app: "Safari", title: "Welcome", iconID: "a")],
                                              icons: ["a": Data([1, 2, 3])]))),
        ("windowListWithApps", .windowList(WindowList(windows: [SharedWindow(id: id, app: "Safari", title: "Welcome", iconID: "a")],
                                                      icons: ["a": Data([1, 2, 3])],
                                                      apps: [LaunchableApp(id: id, name: "Notes", iconID: "b")]))),
        ("windowRefresh", .windowRequest(WindowRequest())),
        ("windowForward", .windowRequest(WindowRequest(id: id, bringForward: true))),
        ("windowLaunch", .windowRequest(WindowRequest(quality: .text, targetFPS: 120, preferredCodec: .h264, launchAppID: id))),
        ("windowIcons", .windowRequest(WindowRequest(iconIDs: ["b", "c"]))),
        ("windowPaused", .hostStatus(HostStatus(isScreenLocked: false, isSecureInputActive: false, inputPath: .native,
                                                isWindowPaused: true))),
        ("windowRequest", .windowRequest(WindowRequest(id: id, resize: Viewport(widthPoints: 820, heightPoints: 610, scale: 2),
                                                       quality: .text, targetFPS: 120, preferredCodec: .h264))),
        ("appList", .appList(AppList(apps: [
            RunningApp(pid: 4242, bundleID: "com.apple.Safari", name: "Safari", isFront: true, isHidden: false, iconID: "3f2a9c01b7e4d5a6"),
            RunningApp(pid: 77, bundleID: nil, name: "Ünïcode Tool ✓", isFront: false, isHidden: true, iconID: "0011223344556677"),
        ]))),
        ("appIcon", .appIcon(AppIcon(iconID: "3f2a9c01b7e4d5a6", png: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0xFF])))),
        ("textFocus", .textFocus(TextFocus(isTextField: true))),
        ("authResultAgents", .authResult(AuthResult(status: .ok,
                                                    capabilities: HostCapabilities(codecs: [.hevc], canManageVirtualDisplay: false, clipboard: true, maxFPS: 120,
                                                                                   platform: .macOS, agents: true)))),
        ("authResultCursorVisibility", .authResult(AuthResult(status: .ok,
                                                              capabilities: HostCapabilities(codecs: [.hevc], canManageVirtualDisplay: false, clipboard: true,
                                                                                             maxFPS: 120, platform: .macOS, cursorVisibility: true)))),
        ("authResultStillFrame", .authResult(AuthResult(status: .ok,
                                                        capabilities: HostCapabilities(codecs: [.hevc], canManageVirtualDisplay: false, clipboard: true,
                                                                                       maxFPS: 120, platform: .macOS, stillFrame: true)))),
        ("helloStillFrame", .hello(Hello(clientName: "iPad", deviceModel: "iPad16,6", appVersion: "1.0", clientPublicKey: key32,
                                         supportedCodecs: [.hevc, .h264], maxDecodeWidth: 4096, maxDecodeHeight: 2304,
                                         viewport: Viewport(widthPoints: 1210, heightPoints: 834, scale: 2),
                                         features: ClientFeatures(macAudio: true, stillFrame: true)))),
        ("agentControlApprove", .agentControl(AgentControl(action: .approve, agentID: "9C1D2E3F-4A5B-4C6D-8E7F-0A1B2C3D4E5F",
                                                           approvalID: "a12", remember: true))),
        ("agentControlPauseAll", .agentControl(AgentControl(action: .pause))),
        ("agentStateWorking", .agentState(AgentState(agents: [
            AgentSummary(id: "9C1D2E3F-4A5B-4C6D-8E7F-0A1B2C3D4E5F", name: "Claude Code", kind: "claudeCode", color: 3, state: .working,
                         activity: "Pressing “New issue” in Safari", point: AgentPoint(displayID: 1, x: 1180.5, y: 240.25), unreadReports: 1),
            AgentSummary(id: "0F1E2D3C-4B5A-4968-8776-655443322110", name: "Codex", kind: "codex", color: 5, state: .pausedForYou),
        ], approvals: [
            AgentApproval(id: "a12", agentID: "9C1D2E3F-4A5B-4C6D-8E7F-0A1B2C3D4E5F", title: "Open Terminal?",
                          detail: "Claude Code wants to open Terminal.", bundleID: "com.apple.Terminal", canRemember: true, expiresIn: 118),
        ], isPaused: false, revision: 4_294_967_295))),
        ("clipboard", .clipboard(ClipboardPayload(text: "Line one\nLíne two ✓", imagePNG: Data([0x89, 0x50, 0x4E, 0x47, 0xFF, 0xFE]),
                                                  rtf: Data("{\\rtf1 hi}".utf8)))),
        ("hostCommand", .hostCommand(HostCommandMessage(command: .sleepDisplay))),
        ("hostCommandOpenSiri", .hostCommand(HostCommandMessage(command: .openSiri))),
        ("hostCommandOpenSearch", .hostCommand(HostCommandMessage(command: .openSearch))),
        ("streamStats", .streamStats(StreamStats(captureFPS: 59.5, encodeMillis: 4.25, bitrateKbps: 8_400, targetBitrateKbps: 20_000,
                                                 framesSent: 9_007_199_254_740_993, framesSkipped: 12))),
        ("ping", .ping(Ping(sentAtNanos: 18_446_744_073_709_551_615))),
        ("pong", .pong(Pong(echoNanos: 9_007_199_254_740_993))),
        ("disconnect", .disconnect(DisconnectMessage(reason: "The PC ended the session."))),
        ("disconnectMovedTo", .disconnect(DisconnectMessage(reason: "Now on another device.", movedToName: "Alex’s iPad", movedToModel: "iPad16,6"))),
        ("attachMedia", .attachMedia(AttachMedia(sessionToken: token))),
        ("textInput", .textInput(TextInput(text: "héllo\n\t😀"))),
        ("videoConfig", .videoConfig(VideoConfig(codec: .h264, width: 1600, height: 1000,
                                                 parameterSets: [Data([0x67, 0x64, 0x00, 0x28, 0xAC]), Data([0x68, 0xEE, 0x3C, 0xB0])],
                                                 nalLengthSize: 4, fps: 60))),
        ("hostStatus", .hostStatus(HostStatus(isScreenLocked: true, isSecureInputActive: false, inputPath: .native, message: "The PC is locked",
                                              isDisplayAsleep: false, isScreenUnavailable: false))),
        ("hostStatusAdminApp", .hostStatus(HostStatus(isScreenLocked: false, isSecureInputActive: false, inputPath: .native,
                                                      blockedAdminApp: "Task Manager"))),
        ("hostStatusSecureDesktop", .hostStatus(HostStatus(isScreenLocked: true, isSecureInputActive: false, inputPath: .native,
                                                           message: "The PC is locked", controlsSecureDesktop: true))),
        ("hostStatusHiddenWindow", .hostStatus(HostStatus(isScreenLocked: false, isSecureInputActive: true, inputPath: .native,
                                                          message: "Windows is hiding this window.", canSendEscape: true))),
        ("hostStatusGoingAway", .hostStatus(HostStatus(isScreenLocked: false, isSecureInputActive: false, inputPath: .native,
                                                       goingAway: .quitting))),
        ("fileOffer", .fileOffer(FileOffer(id: id, name: "Quarterly Report.pdf", byteCount: 70_000_000_000,
                                           modified: Date(timeIntervalSinceReferenceDate: 780_000_000.5), uti: "com.adobe.pdf"))),
        ("fileAccept", .fileAccept(FileAccept(id: id, resumeOffset: 1_048_576))),
        ("fileAcceptRejected", .fileAccept(FileAccept(id: id, resumeOffset: 0, rejected: "There isn't enough free space for it."))),
        ("fileComplete", .fileComplete(FileComplete(id: id, sha256: key32))),
        ("fileResultOk", .fileResult(FileResult(id: id, ok: true, savedName: "Quarterly Report 2.pdf"))),
        ("fileResultError", .fileResult(FileResult(id: id, ok: false, error: "The file arrived damaged. Try sending it again."))),
        ("fileCancel", .fileCancel(FileCancel(id: id))),
        ("videoFrame", .videoFrame(VideoFrame(sequence: 42, captureNanos: 123_456_789_012, isKeyframe: true, width: 1600, height: 1000,
                                              data: Data([0, 0, 0, 5, 0x65, 0x88, 0x84, 0x00, 0x21])))),
        ("stillFramePNG", .stillFrame(StillFrame(sequence: 42, width: 1600, height: 1000, format: .png,
                                                 data: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])))),
        ("stillFrameJPEG", .stillFrame(StillFrame(sequence: 0x0102_0304_0506_0708, width: 3024, height: 1964, format: .jpeg,
                                                  data: Data([0xFF, 0xD8, 0xFF, 0xD9])))),
        ("pointerEvent", .pointerEvent(PointerEvent(action: .down, button: .right, x: 400.5, y: 250.25, clickCount: 2, modifiers: [.shift, .command]))),
        ("scrollEvent", .scrollEvent(ScrollEvent(phase: .ended, momentum: .none, isContinuous: true, deltaX: -1.5, deltaY: 12.75, x: 100, y: 200,
                                                 velocityX: -30, velocityY: 640.5, modifiers: [.control]))),
        ("pointerEventMoveBy", .pointerEvent(PointerEvent(action: .moveBy, x: -12.5, y: 3.25))),
        ("stylusEvent", .stylusEvent(StylusEvent(phase: .move, x: 812.5, y: 433.25, pressure: 0.625, altitude: 0.75, azimuth: -1.5, clickCount: 2,
                                                 modifiers: [.shift]))),
        ("touchEvent", .touchEvent(TouchEvent(contacts: [TouchContact(id: 0, phase: .move, x: 812.5, y: 433.25),
                                                        TouchContact(id: 1, phase: .down, x: -0.5, y: 1439.75),
                                                        TouchContact(id: 3, phase: .up, x: 20, y: 30),
                                                        TouchContact(id: 15, phase: .cancel, x: 2559, y: 0)],
                                              modifiers: [.command, .option]))),
        ("touchEventEmpty", .touchEvent(TouchEvent(contacts: []))),
        ("touchEventTimed", .touchEvent(TouchEvent(contacts: [TouchContact(id: 0, phase: .down, x: 100.5, y: 200.25),
                                                             TouchContact(id: 1, phase: .move, x: 300, y: 400)],
                                                   modifiers: [.shift],
                                                   timing: TouchTiming(sampleTimeMicros: 12_345_678_901, sampleAgeMicros: 15_000)))),
        ("keyEvent", .keyEvent(KeyEvent(keyCode: 0x7E, isDown: true, modifiers: [.control, .function], isRepeat: true))),
        ("fileChunkToClient", .fileChunkToClient(FileChunk(id: id, offset: 262_144, data: Data([1, 2, 3, 4, 5])))),
        ("fileChunkToHost", .fileChunkToHost(FileChunk(id: id, offset: 0x0102_0304_0506_0708, data: Data([0xFF])))),
        ("helloLiveMic", .hello(Hello(clientName: "iPad", deviceModel: "iPad16,6", appVersion: "1.0", clientPublicKey: key32,
                                      supportedCodecs: [.hevc, .h264], maxDecodeWidth: 4096, maxDecodeHeight: 2304,
                                      viewport: Viewport(widthPoints: 1210, heightPoints: 834, scale: 2),
                                      features: ClientFeatures(dictation: true, macAudio: true, liveMic: true)))),
        ("authResultLiveMic", .authResult(AuthResult(status: .ok,
                                                       capabilities: HostCapabilities(codecs: [.hevc], canManageVirtualDisplay: false, clipboard: true, maxFPS: 120,
                                                                                      platform: .macOS, liveMic: true)))),
        ("liveMicControlStart", .liveMicControl(LiveMicControl(action: .start, streamID: id, sampleRate: 48_000, channels: 1))),
        ("liveMicControlStop", .liveMicControl(LiveMicControl(action: .stop, streamID: id))),
        ("liveMicStatusActive", .liveMicStatus(LiveMicStatus(state: .active, streamID: id))),
        ("liveMicStatusDriverMissing", .liveMicStatus(LiveMicStatus(state: .driverMissing, message: "Install Casement Microphone in Casement Host Settings."))),
        ("liveMicStatusHostListening", .liveMicStatus(LiveMicStatus(state: .ready, hostListening: true))),
        ("liveMicAudio", .liveMicAudio(LiveMicAudio(streamID: id, sequence: 7, sampleRate: 48_000, pcm16: Data([0x00, 0x01, 0xFE, 0xFF, 0x34, 0x12])))),
    ]

    static var golden: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() // Packages/VantageCore
            .deletingLastPathComponent().deletingLastPathComponent() // repo root
            .appending(path: "WindowsHost/tests/golden", directoryHint: .isDirectory)
    }

    @Test(arguments: vectors.map(\.0))
    func swiftVectorsAreCommittedAndStable(name: String) throws {
        let message = try #require(Self.vectors.first { $0.0 == name }?.1)
        let frame = try message.encodedFrame()
        let url = Self.golden.appending(path: "swift/\(name).frame")
        if ProcessInfo.processInfo.environment["VANTAGE_WRITE_GOLDEN"] == "1" {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try frame.write(to: url)
        }
        // Compare what the committed bytes mean, so a reordered or reformatted file still passes.
        let committed = try Data(contentsOf: url)
        try Self.expectSameMessage(committed, as: message)
    }

    @Test(arguments: vectors.map(\.0))
    func csharpVectorsDecodeToTheSameMessage(name: String) throws {
        let message = try #require(Self.vectors.first { $0.0 == name }?.1)
        let frame = try Data(contentsOf: Self.golden.appending(path: "csharp/\(name).frame"))
        try Self.expectSameMessage(frame, as: message)
    }

    /// The frame's header is right, and its payload decodes (with the real decoder) to a message
    /// whose encoding means the same as the expected one; for JSON, the raw bytes do too (so a
    /// stray or misspelled key the decoder would skip still fails).
    static func expectSameMessage(_ frame: Data, as expected: Message) throws {
        let header = try Frame.Header.decode(frame.prefix(Frame.headerLength))
        #expect(header.kind == expected.kind)
        #expect(Int(header.length) == frame.count - Frame.headerLength)
        let payload = Data(frame.dropFirst(Frame.headerLength))
        let decoded = try Message.decode(kind: header.kind, payload: payload)
        let ours = try expected.encodedPayload()
        if expected.kind.isBinary || payload.isEmpty {
            #expect(payload == ours)
            #expect(try decoded.encodedPayload() == ours)
        } else {
            #expect(try canonical(payload) == canonical(ours))
            #expect(try canonical(decoded.encodedPayload()) == canonical(ours))
        }
    }

    /// Sorted keys, numbers by value: two encodings of the same JSON compare equal.
    static func canonical(_ json: Data) throws -> Data {
        let object = try JSONSerialization.jsonObject(with: json, options: [.fragmentsAllowed])
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes])
    }

    @Test func windowButtonsOmitAbsentFieldsAndGateBySessionKind() throws {
        let legacyOptions = WindowOptions(fillWindows: true, reportTextFocus: false)
        let encoded = try Message.windowOptions(legacyOptions).encodedPayload()
        let jsonObject = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(jsonObject["reportWindowButtons"] == nil)
        #expect(jsonObject["reportPromptFocus"] == nil)
        #expect(jsonObject["focusedAppBundleID"] == nil)
        #expect(jsonObject["ignoreStageManager"] == nil)
        let command = try Message.appCommand(AppCommand(action: .icons)).encodedPayload()
        #expect(!String(decoding: command, as: UTF8.self).contains("pixels"))

        let decodedOptions = try Message.decode(kind: .windowOptions, payload: encoded)
        guard case .windowOptions(let roundTripped) = decodedOptions else {
            Issue.record("expected windowOptions")
            return
        }
        #expect(roundTripped.reportWindowButtons == nil)

        let snapshot = WindowButtonsSnapshot(displayID: 42, revision: 3, windows: [
            WindowButtonCluster(token: "tok1", buttons: [
                WindowButton(kind: .close, x: 0.1, y: 0.1, width: 0.02, height: 0.03, enabled: true),
            ]),
        ])
        let snapData = try Message.windowButtons(snapshot).encodedPayload()
        let snapJSON = try #require(JSONSerialization.jsonObject(with: snapData) as? [String: Any])
        let clusters = try #require(snapJSON["windows"] as? [[String: Any]])
        let buttons = try #require(clusters.first?["buttons"] as? [[String: Any]])
        #expect(buttons.first?["isFullScreen"] == nil)

        let action = WindowButtonAction(token: "tok1", revision: 3, displayID: 42, button: .zoom)
        let actionData = try Message.windowButtonAction(action).encodedPayload()
        guard case .windowButtonAction(let decodedAction) = try Message.decode(kind: .windowButtonAction, payload: actionData) else {
            Issue.record("expected windowButtonAction")
            return
        }
        #expect(decodedAction == action)

        let hello = Hello(clientName: "iPad", deviceModel: "iPad16,6", appVersion: "1.0", clientPublicKey: Self.key32,
                          supportedCodecs: [.hevc], maxDecodeWidth: 4096, maxDecodeHeight: 2304, viewport: nil)
        let abilities = SessionAdmission.HostAbilities(platform: .macOS, screenRecordingGranted: true, accessibilityGranted: true,
                                                       canManageVirtualDisplay: true, dictationEngines: [], appsAndWindows: true,
                                                       windowButtons: true, promptFocus: true, appMode: true)
        let screen = SessionAdmission.capabilities(for: .screen, hello: hello, host: abilities)
        #expect(screen.promptFocus == true && screen.appMode == true)
        var pc = abilities
        pc.platform = .windows
        let other = SessionAdmission.capabilities(for: .screen, hello: hello, host: pc)
        #expect(other.promptFocus == nil && other.appMode == nil)
        for kind in [SessionAdmission.Kind.availabilityCheck, .filesOnly, .inputOnly, .window] {
            let caps = SessionAdmission.capabilities(for: kind, hello: hello, host: abilities)
            let json = try JSONEncoder().encode(caps)
            let fields = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
            #expect(fields["promptFocus"] == nil && fields["appMode"] == nil)
        }
        #expect(SessionAdmission.capabilities(for: .screen, hello: hello, host: abilities).windowButtons == true)
        #expect(SessionAdmission.capabilities(for: .availabilityCheck, hello: hello, host: abilities).windowButtons == nil)
        #expect(SessionAdmission.capabilities(for: .filesOnly, hello: hello, host: abilities).windowButtons == nil)
        #expect(SessionAdmission.capabilities(for: .inputOnly, hello: hello, host: abilities).windowButtons == nil)
        #expect(SessionAdmission.capabilities(for: .window, hello: hello, host: abilities).windowButtons == nil)
    }

    @Test func liveMicOmitsAbsentFieldsGatesBySessionAndValidatesLengths() throws {
        let legacyHello = Hello(clientName: "iPad", deviceModel: "iPad16,6", appVersion: "1.0", clientPublicKey: Self.key32,
                                supportedCodecs: [.hevc], maxDecodeWidth: 4096, maxDecodeHeight: 2304, viewport: nil,
                                features: ClientFeatures(dictation: true, macAudio: true))
        let legacyData = try Message.hello(legacyHello).encodedPayload()
        let legacyJSON = try #require(JSONSerialization.jsonObject(with: legacyData) as? [String: Any])
        let legacyFeatures = try #require(legacyJSON["features"] as? [String: Any])
        #expect(legacyFeatures["liveMic"] == nil)

        let liveMicHello = Hello(clientName: "iPad", deviceModel: "iPad16,6", appVersion: "1.0", clientPublicKey: Self.key32,
                                 supportedCodecs: [.hevc], maxDecodeWidth: 4096, maxDecodeHeight: 2304, viewport: nil,
                                 features: ClientFeatures(liveMic: true))
        let abilities = SessionAdmission.HostAbilities(platform: .macOS, screenRecordingGranted: true, accessibilityGranted: true,
                                                       canManageVirtualDisplay: true, dictationEngines: [], liveMic: true)
        #expect(SessionAdmission.capabilities(for: .screen, hello: liveMicHello, host: abilities).liveMic == true)
        #expect(SessionAdmission.capabilities(for: .screen, hello: legacyHello, host: abilities).liveMic == nil)
        #expect(SessionAdmission.capabilities(for: .availabilityCheck, hello: liveMicHello, host: abilities).liveMic == nil)
        #expect(SessionAdmission.capabilities(for: .filesOnly, hello: liveMicHello, host: abilities).liveMic == nil)
        #expect(SessionAdmission.capabilities(for: .inputOnly, hello: liveMicHello, host: abilities).liveMic == nil)
        #expect(SessionAdmission.capabilities(for: .window, hello: liveMicHello, host: abilities).liveMic == nil)

        let control = LiveMicControl(action: .stop, streamID: Self.id)
        let controlData = try Message.liveMicControl(control).encodedPayload()
        let controlJSON = try #require(JSONSerialization.jsonObject(with: controlData) as? [String: Any])
        #expect(controlJSON["sampleRate"] == nil)
        #expect(controlJSON["channels"] == nil)

        // Malformed binary payloads must be rejected.
        #expect(throws: BinaryDecodingError.self) {
            _ = try LiveMicAudio.decode(Data(repeating: 0, count: LiveMicAudio.headerLength - 1))
        }
        #expect(throws: LiveMicDecodeError.self) {
            _ = try LiveMicAudio.decode(Data(repeating: 0, count: LiveMicAudio.headerLength + 3))
        }
        #expect(throws: LiveMicDecodeError.self) {
            _ = try LiveMicAudio.decode(Data(repeating: 0, count: LiveMicAudio.maxPayloadBytes + 2))
        }
        // Exact max boundary with even PCM succeeds.
        let maxValid = try LiveMicAudio.decode(Data(repeating: 0, count: LiveMicAudio.maxPayloadBytes))
        #expect(maxValid.pcm16.count == LiveMicAudio.maxPCMBytes)
    }

    @Test func touchTimestampsGateByTouchAndRejectMalformedTrailingBytes() throws {
        let hello = Hello(clientName: "iPad", deviceModel: "iPad16,6", appVersion: "1.0", clientPublicKey: Self.key32,
                          supportedCodecs: [.hevc], maxDecodeWidth: 4096, maxDecodeHeight: 2304, viewport: nil)
        let withTouch = SessionAdmission.HostAbilities(platform: .macOS, screenRecordingGranted: true, accessibilityGranted: true,
                                                       canManageVirtualDisplay: true, dictationEngines: [], touch: true)
        let withoutTouch = SessionAdmission.HostAbilities(platform: .macOS, screenRecordingGranted: true, accessibilityGranted: true,
                                                          canManageVirtualDisplay: true, dictationEngines: [], touch: false)
        #expect(SessionAdmission.capabilities(for: .screen, hello: hello, host: withTouch).touchTimestamps == true)
        #expect(SessionAdmission.capabilities(for: .screen, hello: hello, host: withoutTouch).touchTimestamps == nil)

        let untimed = TouchEvent(contacts: [TouchContact(id: 0, phase: .down, x: 10, y: 20)])
        let untimedData = untimed.encode()
        #expect(untimedData.count == 15)
        let decodedUntimed = try TouchEvent.decode(untimedData)
        #expect(decodedUntimed.timing == nil)

        let timed = TouchEvent(contacts: [TouchContact(id: 0, phase: .down, x: 10, y: 20)],
                               modifiers: [.command],
                               timing: TouchTiming(sampleTimeMicros: 999_000, sampleAgeMicros: 12_500))
        let timedData = timed.encode()
        #expect(timedData.count == 27)
        #expect(try TouchEvent.decode(timedData) == timed)

        var badTrailing = untimedData
        badTrailing.append(contentsOf: [1, 2, 3, 4, 5])
        #expect(throws: BinaryDecodingError.self) {
            _ = try TouchEvent.decode(badTrailing)
        }
        var tooManyTrailing = timedData
        tooManyTrailing.append(contentsOf: [0, 0, 0, 0])
        #expect(throws: BinaryDecodingError.self) {
            _ = try TouchEvent.decode(tooManyTrailing)
        }
    }

    @Test func searchCapabilityGatesBySession() {
        let hello = Hello(clientName: "iPad", deviceModel: "iPad16,6", appVersion: "1.0", clientPublicKey: Self.key32,
                          supportedCodecs: [.hevc], maxDecodeWidth: 4096, maxDecodeHeight: 2304, viewport: nil)
        let abilities = SessionAdmission.HostAbilities(platform: .macOS, screenRecordingGranted: true, accessibilityGranted: true,
                                                       canManageVirtualDisplay: true, dictationEngines: [], search: true)
        #expect(SessionAdmission.capabilities(for: .screen, hello: hello, host: abilities).search == true)
        #expect(SessionAdmission.capabilities(for: .inputOnly, hello: hello, host: abilities).search == true)
        #expect(SessionAdmission.capabilities(for: .availabilityCheck, hello: hello, host: abilities).search == nil)
        #expect(SessionAdmission.capabilities(for: .filesOnly, hello: hello, host: abilities).search == nil)
        #expect(SessionAdmission.capabilities(for: .window, hello: hello, host: abilities).search == nil)
    }

    @Test func windowLaunchOmitsAbsentFields() throws {
        let legacyList = try Message.windowList(WindowList(windows: [])).encodedPayload()
        let legacyListJSON = try #require(JSONSerialization.jsonObject(with: legacyList) as? [String: Any])
        #expect(legacyListJSON["apps"] == nil)

        let legacyReq = try Message.windowRequest(WindowRequest()).encodedPayload()
        let legacyReqJSON = try #require(JSONSerialization.jsonObject(with: legacyReq) as? [String: Any])
        #expect(legacyReqJSON["launchAppID"] == nil)
        #expect(legacyReqJSON["iconIDs"] == nil)
    }
}
