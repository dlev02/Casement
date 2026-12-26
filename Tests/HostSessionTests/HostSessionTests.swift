import CoreVideo
import Foundation
import ImageIO
import Network
import Synchronization
import Testing
import VantageCore
@testable import VantageHostSession

/// The Mac host's real `HostSession` over loopback, on `SyntheticHostEnvironment`: what the
/// Windows host's `HostListenerTests` check of its session, for the Mac's copy of the protocol.
@Suite(.serialized, .timeLimit(.minutes(2)))
struct HostSessionTests {
    /// A signed window connection must never become a screen, even when the same key owns
    /// both. Exercise the wire, source, encoder and handoff together, including a stale choice.
    @Test func aWindowCannotTakeOverOrFallBackToTheDesktop() async throws {
        let host = try await TestHost(stopDelay: .zero)
        defer { host.stop() }
        let client = TestClient()
        let (desktop, _) = try await client.connect(to: host.port, pairingCode: "246810")
        let screen = Message.selectDisplay(SelectDisplay(selection: .display(1), targetFPS: 30, quality: .auto))
        try await desktop.send(screen)
        _ = try await next(.videoFrame, on: desktop)
        let (channel, result) = try await client.connect(to: host.port, pairingCode: nil, window: true)
        #expect(result.status == .ok && result.displays == nil && result.capabilities?.windowSharing == true)
        try await channel.send(screen)
        try await channel.send(.windowRequest(WindowRequest()))
        guard case .windowList(let list)? = try await channel.receive() else { throw Failure.unexpected }
        let chosen = try #require(list.windows.first)
        let other = try #require(list.windows.last)
        try await channel.send(.windowRequest(WindowRequest(id: chosen.id)))
        _ = try await next(.videoFrame, on: channel)
        try await channel.send(.windowRequest(WindowRequest(id: chosen.id, resize: Viewport(widthPoints: 680, heightPoints: 440, scale: 2))))
        guard case .streamConfig(let config) = try await next(.streamConfig, on: channel) else { throw Failure.unexpected }
        #expect(config.display.pixelWidth == 1360 && config.display.pixelHeight == 880)
        try await channel.send(screen)
        try await channel.send(.windowRequest(WindowRequest(id: other.id)))
        _ = try await next(.disconnect, on: channel)
        #expect(host.captures.made == 1, "only the original desktop used the display capture factory")
        try await desktop.send(.ping(Ping(sentAtNanos: 42)))
        _ = try await next(.pong, on: desktop)
        await channel.close()
        await desktop.close()
    }

    @Test func aWindowSessionWakesASleepingDisplayAndCanLaunchAnApp() async throws {
        let host = try await TestHost(displayAsleep: true, unopenableAppName: "Preview")
        defer { host.stop() }
        let client = TestClient()
        let (channel, result) = try await client.connect(to: host.port, pairingCode: "246810", window: true)
        #expect(result.status == .ok && result.capabilities?.windowSharing == true)
        #expect(!host.display.isAsleep, "connecting a window session wakes a sleeping display")

        try await channel.send(.windowRequest(WindowRequest()))
        guard case .windowList(let list)? = try await channel.receive() else { throw Failure.unexpected }
        let apps = try #require(list.apps)
        let messages = try #require(apps.first { $0.name == "Messages" })
        let preview = try #require(apps.first { $0.name == "Preview" })

        // Lazy app icon lookup returns an `appIcon` while the picker is open.
        try await channel.send(.windowRequest(WindowRequest(iconIDs: [messages.iconID])))
        guard case .appIcon(let icon) = try await next(.appIcon, on: channel) else { throw Failure.unexpected }
        #expect(icon.iconID == messages.iconID && !icon.png.isEmpty)

        // An app that doesn't open a window refreshes the picker instead of disconnecting.
        try await channel.send(.windowRequest(WindowRequest(targetFPS: 60, launchAppID: preview.id)))
        guard case .windowList(let refreshed)? = try await channel.receive() else { throw Failure.unexpected }
        let messagesAgain = try #require(refreshed.apps?.first { $0.name == "Messages" })

        // Launching an app that opens a window binds its handle and streams immediately.
        try await channel.send(.windowRequest(WindowRequest(targetFPS: 60, launchAppID: messagesAgain.id)))
        guard case .streamConfig(let config) = try await next(.streamConfig, on: channel) else { throw Failure.unexpected }
        #expect(config.windowControl == true && config.windowResize == true)
        _ = try await next(.videoFrame, on: channel)
        await channel.close()
    }

    @Test func openSearchCommandRunsDedicatedLauncherOrChord() async throws {
        let handledCount = Mutex(0)
        do {
            let host = try await TestHost(openSearch: {
                handledCount.withLock { $0 += 1 }
                return .handled
            })
            defer { host.stop() }
            let (channel, result) = try await TestClient().connect(to: host.port, pairingCode: "246810")
            #expect(result.capabilities?.search == true)
            try await channel.send(.selectDisplay(SelectDisplay(selection: .display(1), targetFPS: 30, quality: .auto)))
            _ = try await next(.videoFrame, on: channel)
            try await channel.send(.hostCommand(HostCommandMessage(command: .openSearch)))
            try await channel.send(.ping(Ping(sentAtNanos: 1)))
            _ = try await next(.pong, on: channel)
            #expect(handledCount.withLock { $0 } == 1)
            await channel.close()
        }

        final class RecordingInput: InputSink, @unchecked Sendable {
            private let keys = Mutex<[KeyEvent]>([])
            var recorded: [KeyEvent] { keys.withLock { $0 } }
            func updateDisplayFrame(_ frame: CGRect) {}
            func updateDisplay(id: UInt32, frame: CGRect) {}
            func followPointer() {}
            func handle(_ event: PointerEvent) {}
            func handle(_ event: StylusEvent) {}
            func handle(_ event: TouchEvent) {}
            func handle(_ event: ScrollEvent) {}
            func handle(_ event: KeyEvent) { keys.withLock { $0.append(event) } }
            func typeText(_ text: String) {}
            func pressPaste() {}
            func releaseAll() {}
        }
        let recorder = RecordingInput()
        do {
            let host = try await TestHost(openSearch: { .pressChord(keyCode: 0x31, modifiers: .option) },
                                          makeInputSink: { _, _ in recorder })
            defer { host.stop() }
            let (channel, _) = try await TestClient().connect(to: host.port, pairingCode: "246810")
            try await channel.send(.selectDisplay(SelectDisplay(selection: .display(1), targetFPS: 30, quality: .auto)))
            _ = try await next(.videoFrame, on: channel)
            try await channel.send(.hostCommand(HostCommandMessage(command: .openSearch)))
            try await channel.send(.ping(Ping(sentAtNanos: 2)))
            _ = try await next(.pong, on: channel)
            #expect(recorder.recorded == [
                KeyEvent(keyCode: 0x31, isDown: true, modifiers: .option),
                KeyEvent(keyCode: 0x31, isDown: false, modifiers: .option),
            ])
            await channel.close()
        }
    }

    @Test func openingBeforeDisplaySelectionPreservesLaunchingUntilTheWindowAppears() async throws {
        let host = try await TestHost()
        defer { host.stop() }
        let (channel, _) = try await TestClient().connect(to: host.port, pairingCode: "246810")
        let id = "at.studio.AsideBrowser"
        // Start with the synthetic app installed but quit.
        try await channel.send(.appCommand(AppCommand(action: .quit, pid: 513, bundleID: id)))
        try await channel.send(.windowOptions(WindowOptions(focusedAppBundleID: id)))
        try await channel.send(.appCommand(AppCommand(action: .open, bundleID: id)))
        try await channel.send(.selectDisplay(SelectDisplay(selection: .display(1), targetFPS: 30, quality: .auto)))
        guard case .appFocus(let launch) = try await next(.appFocus, on: channel) else { throw Failure.unexpected }
        try #require(launch.bundleID == id && launch.state == .launching && launch.width == nil)
        guard case .appFocus(let ready) = try await next(.appFocus, on: channel) else { throw Failure.unexpected }
        #expect(ready.bundleID == id && ready.displayID == launch.displayID && ready.state == .ready && ready.width != nil)
        await channel.close()
    }

    @Test func desktopFocusFollowsDisplaySelectionAndBundleCommands() async throws {
        let host = try await TestHost(prompt: true)
        defer { host.stop() }
        let (channel, result) = try await TestClient().connect(to: host.port, pairingCode: "246810")
        #expect(result.capabilities?.promptFocus == true && result.capabilities?.appMode == true)
        let id = "at.studio.AsideBrowser"
        try await channel.send(.windowOptions(WindowOptions(reportPromptFocus: true)))
        try await channel.send(.selectDisplay(SelectDisplay(selection: .display(1), targetFPS: 30, quality: .auto)))
        guard case .hostStatus(let status) = try await next(.hostStatus, on: channel) else { throw Failure.unexpected }
        #expect(status.isSecureInputActive)
        guard case .promptFocus(let prompts) = try await next(.promptFocus, on: channel) else { throw Failure.unexpected }
        #expect(prompts.prompts.first?.acceptsPassword == true)
        try await channel.send(.windowOptions(WindowOptions(reportPromptFocus: true)))
        guard case .promptFocus(let refreshed) = try await next(.promptFocus, on: channel) else { throw Failure.unexpected }
        #expect(refreshed.revision > prompts.revision && refreshed.prompts == prompts.prompts)
        try await channel.send(.windowOptions(WindowOptions(reportPromptFocus: false)))
        try await channel.send(.windowOptions(WindowOptions(reportPromptFocus: true)))
        guard case .promptFocus(let resumed) = try await next(.promptFocus, on: channel) else { throw Failure.unexpected }
        #expect(resumed.revision > refreshed.revision)
        try await channel.send(.windowOptions(WindowOptions(ignoreStageManager: true, focusedAppBundleID: id)))
        guard case .appFocus(let app) = try await next(.appFocus, on: channel) else { throw Failure.unexpected }
        #expect(app.bundleID == id && app.displayID == prompts.displayID && app.state == .ready)
        #expect((app.y ?? 0) > 0 && (app.y ?? 0) + (app.height ?? 0) == 1)
        try await channel.send(.appCommand(AppCommand(action: .icons, bundleID: id, pixels: 900)))
        guard case .appIcon(let icon) = try await next(.appIcon, on: channel),
              let source = CGImageSourceCreateWithData(icon.png as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw Failure.unexpected }
        #expect(icon.iconID == id && image.width == 512)
        try await channel.send(.appCommand(AppCommand(action: .quit, pid: 513, bundleID: id)))
        guard case .appFocus(let closed) = try await next(.appFocus, on: channel) else { throw Failure.unexpected }
        #expect(closed.state == .noWindow)
        try await channel.send(.appCommand(AppCommand(action: .open, bundleID: id)))
        guard case .appFocus(let launch) = try await next(.appFocus, on: channel),
              case .appFocus(let ready) = try await next(.appFocus, on: channel) else { throw Failure.unexpected }
        #expect(launch.state == .launching && ready == app)
        try await channel.send(.windowOptions(WindowOptions(focusedAppBundleID: "example.absent")))
        guard case .appFocus(let missing) = try await next(.appFocus, on: channel) else { throw Failure.unexpected }
        #expect(missing.state == .notInstalled && missing.width == nil)
        await channel.close()
    }

    @Test func pairingThenStreamStartsWithStatusConfigAndAKeyframe() async throws {
        let host = try await TestHost()
        defer { host.stop() }
        let client = TestClient()
        // Not paired, no code: pairing required, and the session stays open for another try.
        let (first, result) = try await client.connect(to: host.port, pairingCode: nil)
        #expect(result.status == .pairingRequired)
        await first.close()
        // The right code pairs; the result carries the synthetic display and the Mac's abilities.
        let (connection, paired) = try await client.connect(to: host.port, pairingCode: "246810")
        #expect(paired.status == .ok)
        #expect(paired.displays?.first?.name == "Vantage Synthetic Display")
        #expect(paired.capabilities?.curtain == true)
        #expect(paired.capabilities?.platform == .macOS)
        #expect(host.trust.isTrusted(client.identity.publicKeyData))

        try await connection.send(.selectDisplay(SelectDisplay(selection: .fitViewport(Viewport(widthPoints: 1210, heightPoints: 834, scale: 2)),
                                                               targetFPS: 60, quality: .auto, preferredCodec: .h264)))
        var order: [MessageKind] = []
        var firstFrame: VideoFrame?
        var config: StreamConfig?
        while firstFrame == nil, let message = try await connection.receive() {
            order.append(message.kind)
            switch message {
            case .videoFrame(let frame): firstFrame = frame
            case .streamConfig(let stream): config = stream
            default: break
            }
        }
        let status = try #require(order.firstIndex(of: .hostStatus))
        let stream = try #require(order.firstIndex(of: .streamConfig))
        let video = try #require(order.firstIndex(of: .videoConfig))
        #expect(status < stream && stream < video && video == order.count - 2)
        #expect(config?.codec == .h264)
        #expect(config?.display.pointWidth == 1210)
        let frame = try #require(firstFrame)
        #expect(frame.isKeyframe && frame.sequence == 0 && frame.width == 2420)

        // A keyframe request is answered with an IDR within a moment.
        for _ in 0..<2 { _ = try await next(.videoFrame, on: connection) }
        try await connection.send(.requestKeyframe)
        let started = ContinuousClock.now
        var keyframe = false
        while !keyframe, ContinuousClock.now - started < .seconds(2) {
            if case .videoFrame(let frame) = try await next(.videoFrame, on: connection) { keyframe = frame.isKeyframe }
        }
        #expect(keyframe)

        // Pings are answered at once, even while frames flow.
        try await connection.send(.ping(Ping(sentAtNanos: 9_007_199_254_740_993)))
        guard case .pong(let pong) = try await next(.pong, on: connection) else { throw Failure.unexpected }
        #expect(pong.echoNanos == 9_007_199_254_740_993)
        await connection.close()
    }

    /// One screen at a time (`ScreenHandoff`): another device signing in for the screen takes it,
    /// and the first hears where it went; files from a third device displace nothing.
    @Test func aSecondDeviceTakesTheScreenOver() async throws {
        let host = try await TestHost()
        defer { host.stop() }
        let first = TestClient(), second = TestClient(), third = TestClient()
        for client in [first, second, third] { host.trust.trusted.insert(DeviceIdentity.fingerprint(of: client.identity.publicKeyData)) }
        let (a, _) = try await first.connect(to: host.port, pairingCode: nil)
        try await a.send(.selectDisplay(SelectDisplay(selection: .display(1), targetFPS: 30, quality: .auto, preferredCodec: .h264)))
        _ = try await next(.videoFrame, on: a)

        let (files, filesResult) = try await third.connect(to: host.port, pairingCode: nil, filesOnly: true)
        #expect(filesResult.status == .ok)
        try await a.send(.ping(Ping(sentAtNanos: 7)))
        guard case .pong(let pong) = try await next(.pong, on: a) else { throw Failure.unexpected }
        #expect(pong.echoNanos == 7, "a files-only session leaves the screen where it is")

        let (b, result) = try await second.connect(to: host.port, pairingCode: nil, name: "Alex’s iPhone", model: "iPhone18,1")
        #expect(result.status == .ok)
        guard case .disconnect(let goodbye) = try await next(.disconnect, on: a) else { throw Failure.unexpected }
        #expect(goodbye.movedToName == "Alex’s iPhone")
        #expect(goodbye.movedToModel == "iPhone18,1")
        try await b.send(.selectDisplay(SelectDisplay(selection: .display(1), targetFPS: 30, quality: .auto, preferredCodec: .h264)))
        guard case .videoFrame(let frame) = try await next(.videoFrame, on: b) else { throw Failure.unexpected }
        #expect(frame.isKeyframe)
        try await files.send(.ping(Ping(sentAtNanos: 8)))
        guard case .pong(let filesPong) = try await next(.pong, on: files) else { throw Failure.unexpected }
        #expect(filesPong.echoNanos == 8, "the screen moving leaves files alone")
        await a.close()
        await b.close()
        await files.close()
    }

    /// The same device's older screen session (left behind by a relaunched app) ends when its new
    /// one signs in, so the menu never lists the device twice or keeps its Curtain holder.
    @Test func theSameDevicesOlderSessionEndsWhenItComesBack() async throws {
        let host = try await TestHost()
        defer { host.stop() }
        let device = TestClient()
        host.trust.trusted.insert(DeviceIdentity.fingerprint(of: device.identity.publicKeyData))
        let (old, _) = try await device.connect(to: host.port, pairingCode: nil)
        try await old.send(.selectDisplay(SelectDisplay(selection: .display(1), targetFPS: 30, quality: .auto, preferredCodec: .h264)))
        _ = try await next(.videoFrame, on: old)

        let (new, result) = try await device.connect(to: host.port, pairingCode: nil)
        #expect(result.status == .ok)
        guard case .disconnect = try await next(.disconnect, on: old) else { throw Failure.unexpected }
        try await new.send(.selectDisplay(SelectDisplay(selection: .display(1), targetFPS: 30, quality: .auto, preferredCodec: .h264)))
        guard case .videoFrame(let frame) = try await next(.videoFrame, on: new) else { throw Failure.unexpected }
        #expect(frame.isKeyframe)
        await old.close()
        await new.close()
    }

    @Test func sleepingDisplayIsReportedAndWakeBringsThePictureBack() async throws {
        let host = try await TestHost(displayAsleep: true)
        defer { host.stop() }
        host.trust.trusted.insert(DeviceIdentity.fingerprint(of: TestClient.shared.identity.publicKeyData))
        let (connection, result) = try await TestClient.shared.connect(to: host.port, pairingCode: nil)
        #expect(result.status == .ok) // connecting woke the pretend display
        try await connection.send(.selectDisplay(SelectDisplay(selection: .display(1), targetFPS: 30, quality: .auto, preferredCodec: .h264)))
        guard case .videoFrame(let frame) = try await next(.videoFrame, on: connection) else { throw Failure.unexpected }
        #expect(frame.isKeyframe)

        try await connection.send(.hostCommand(HostCommandMessage(command: .sleepDisplay)))
        var status: HostStatus
        repeat {
            guard case .hostStatus(let next) = try await next(.hostStatus, on: connection) else { throw Failure.unexpected }
            status = next
        } while status.isDisplayAsleep != true
        #expect(status.isScreenUnavailable != true)
        #expect(host.display.isAsleep)

        try await connection.send(.hostCommand(HostCommandMessage(command: .wakeDisplay)))
        repeat {
            guard case .hostStatus(let next) = try await next(.hostStatus, on: connection) else { throw Failure.unexpected }
            status = next
        } while status.isDisplayAsleep != false
        guard case .videoFrame(let back) = try await next(.videoFrame, on: connection) else { throw Failure.unexpected }
        #expect(back.isKeyframe)
        await connection.close()
    }

    @Test func missingPictureIsExplainedUntilFramesReturn() async throws {
        let host = try await TestHost(captureFailsFor: .seconds(4))
        defer { host.stop() }
        host.trust.trusted.insert(DeviceIdentity.fingerprint(of: TestClient.shared.identity.publicKeyData))
        let (connection, _) = try await TestClient.shared.connect(to: host.port, pairingCode: nil)
        try await connection.send(.selectDisplay(SelectDisplay(selection: .display(1), targetFPS: 30, quality: .auto, preferredCodec: .h264)))
        var status: HostStatus
        repeat {
            guard case .hostStatus(let next) = try await next(.hostStatus, on: connection) else { throw Failure.unexpected }
            status = next
        } while status.isScreenUnavailable != true
        // The picture comes back (starting with an IDR) and the note is cleared, in either order.
        var frame: VideoFrame?
        var cleared = false
        let deadline = ContinuousClock.now + .seconds(15)
        while (frame == nil || !cleared), ContinuousClock.now < deadline, let message = try await connection.receive() {
            if case .videoFrame(let video) = message, frame == nil { frame = video }
            if case .hostStatus(let next) = message, next.isScreenUnavailable == false { cleared = true }
        }
        #expect(frame?.isKeyframe == true)
        #expect(cleared)
        await connection.close()
    }


    @Test func reconnectWaitsForAClosingCaptureToReleaseTheDisplay() async throws {
        let host = try await TestHost(stopDelay: .milliseconds(550))
        defer { host.stop() }
        let device = TestClient()
        host.trust.trusted.insert(DeviceIdentity.fingerprint(of: device.identity.publicKeyData))
        let (first, _) = try await device.connect(to: host.port, pairingCode: nil)
        let stream = SelectDisplay(selection: .display(1), targetFPS: 30, quality: .auto, preferredCodec: .h264)
        try await first.send(.selectDisplay(stream))
        _ = try await next(.videoFrame, on: first)
        await first.close()
        try await Task.sleep(for: .milliseconds(50)) // teardown entered, capture still stopping

        let (second, answer) = try await device.connect(to: host.port, pairingCode: nil)
        #expect(answer.status == .ok)
        #expect(host.captures.running == 0, "sign-in must wait for the old capture to let go")
        try await second.send(.selectDisplay(stream))
        _ = try await next(.videoFrame, on: second)
        #expect(host.captures.running == 1)
        await second.close()
        try await host.captures.wait(until: { $0.running == 0 }, for: .seconds(3))
    }

    @Test func aSlowStopNeverErasesTheCaptureThatReplacedIt() async throws {
        // Sleep Display stops capture, and the real capture takes a while to stop. Wake arrives
        // meanwhile and starts a replacement. When the older stop returns, it must not clear the
        // replacement's capture, encoder and pacer: the picture would freeze, and the replacement
        // would never be stopped at teardown.
        let host = try await TestHost(stopDelay: .milliseconds(1500))
        defer { host.stop() }
        host.trust.trusted.insert(DeviceIdentity.fingerprint(of: TestClient.shared.identity.publicKeyData))
        let (connection, _) = try await TestClient.shared.connect(to: host.port, pairingCode: nil)
        try await connection.send(.selectDisplay(SelectDisplay(selection: .display(1), targetFPS: 30, quality: .auto, preferredCodec: .h264)))
        _ = try await next(.videoFrame, on: connection)
        try await connection.send(.hostCommand(HostCommandMessage(command: .sleepDisplay)))
        var status: HostStatus
        repeat {
            guard case .hostStatus(let next) = try await next(.hostStatus, on: connection) else { throw Failure.unexpected }
            status = next
        } while status.isDisplayAsleep != true
        try await connection.send(.hostCommand(HostCommandMessage(command: .wakeDisplay)))
        repeat {
            guard case .hostStatus(let next) = try await next(.hostStatus, on: connection) else { throw Failure.unexpected }
            status = next
        } while status.isDisplayAsleep != false
        // Frames must keep coming well past the moment the older stop returns.
        let awakeAt = ContinuousClock.now
        let closer = Task { try? await Task.sleep(for: .seconds(4)); await connection.close() }
        var late = 0
        while let message = try? await connection.receive() {
            if message.kind == .videoFrame, ContinuousClock.now - awakeAt > .milliseconds(2500) { late += 1 }
        }
        closer.cancel()
        #expect(late > 0, "the picture froze after the older stop returned")
        // Every capture the session made is stopped once the session ends.
        let ended = ContinuousClock.now + .seconds(3)
        while host.captures.unstopped > 0, ContinuousClock.now < ended { try await Task.sleep(for: .milliseconds(100)) }
        #expect(host.captures.made == 2 && host.captures.unstopped == 0)
    }

    @Test func aCaptureStillStartingWhenTheDeviceIsRemovedIsStopped() async throws {
        // The device is removed while its capture is still starting. The teardown's stop finds
        // nothing to stop yet (ScreenCaptureKit has a stream only once `startCapture` returns),
        // so when the start then finishes, the capture must be stopped then, not left running
        // for a session that is gone.
        let host = try await TestHost(startDelay: .milliseconds(1500))
        defer { host.stop() }
        host.trust.trusted.insert(DeviceIdentity.fingerprint(of: TestClient.shared.identity.publicKeyData))
        let (connection, _) = try await TestClient.shared.connect(to: host.port, pairingCode: nil)
        try await connection.send(.selectDisplay(SelectDisplay(selection: .display(1), targetFPS: 30, quality: .auto, preferredCodec: .h264)))
        try await host.captures.wait(until: { $0.made == 1 }, for: .seconds(3))
        await host.removeDevice(DeviceIdentity.fingerprint(of: TestClient.shared.identity.publicKeyData))
        guard case .disconnect = try await next(.disconnect, on: connection) else { throw Failure.unexpected }
        #expect(host.captures.prematureStops == 1 && host.captures.running == 0) // the stop came before the capture existed
        // The start finishes meanwhile; the capture it made is stopped once it does.
        try? await host.captures.wait(until: { $0.started == 1 }, for: .seconds(3))
        try? await host.captures.wait(until: { $0.running == 0 }, for: .seconds(2))
        #expect(host.captures.made == 1 && host.captures.started == 1)
        #expect(host.captures.running == 0, "the capture that finished starting after the device was removed is still running")
        await connection.close()
    }

    /// Security: a device removed while it is still signing in (it kept a challenge waiting for
    /// that moment) is found by the removal and never gets a session. The trust list is left as
    /// it was here, so only the session's own handling is on trial; `SessionAdmissionTests` has
    /// the second look at the list.
    @Test func aDeviceRemovedWhileSigningInGetsNoSession() async throws {
        let host = try await TestHost()
        defer { host.stop() }
        let device = TestClient.shared.identity
        host.trust.trusted.insert(DeviceIdentity.fingerprint(of: device.publicKeyData))
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: host.port)!, using: VantageNetwork.tcpParameters())
        let channel = MessageChannel(connection: connection)
        try await channel.start()
        let nonce = AuthTranscript.randomNonce()
        try await channel.send(.hello(Hello(clientName: "Test iPad", deviceModel: "iPad16,6", appVersion: "1.0", clientPublicKey: device.publicKeyData,
                                            supportedCodecs: [.hevc, .h264], maxDecodeWidth: 4096, maxDecodeHeight: 4096,
                                            viewport: Viewport(widthPoints: 1210, heightPoints: 834, scale: 2), clientNonce: nonce)))
        guard case .challenge(let challenge)? = try await channel.receive() else { throw Failure.unexpected }
        #expect(challenge.isPaired)

        let signature = try device.sign(AuthTranscript.clientBytes(clientNonce: nonce, hostNonce: challenge.nonce, hostPublicKey: challenge.hostPublicKey,
                                                                   clientPublicKey: device.publicKeyData, purpose: .screen))
        await host.removeDevice(DeviceIdentity.fingerprint(of: device.publicKeyData))

        // Drain the removal's goodbye before writing on the closed socket, so a TCP RST from a
        // post-close authenticate can't discard the unread disconnect frame in the kernel buffer.
        let answer = try? await channel.receive()
        #expect(answer?.kind == .disconnect, "a removed device got \(String(describing: answer?.kind)) after removal")
        try? await channel.send(.authenticate(Authenticate(signature: signature)))
        let afterAuth = try? await channel.receive()
        #expect(afterAuth == nil, "a removed device got \(String(describing: afterAuth?.kind)) after its answer")
        #expect(host.liveSessions.isEmpty)
        await channel.close()
    }

    @Test func aLostEncoderAnswerIsWrittenOffByTheSessionsWatchOnAStillScreen() async throws {
        // The capture delivers two frames and then nothing (a still screen), and the encoder's
        // answer to the second never comes. No later frame can notice the stall, so only the
        // session's watch on the encode in flight (`watchStall`) can write it off; it must, and
        // the picture resumes with an IDR within a moment of the one-second limit.
        let host = try await TestHost(frameLimit: 2, lostAnswer: 2)
        defer { host.stop() }
        host.trust.trusted.insert(DeviceIdentity.fingerprint(of: TestClient.shared.identity.publicKeyData))
        let (connection, _) = try await TestClient.shared.connect(to: host.port, pairingCode: nil)
        try await connection.send(.selectDisplay(SelectDisplay(selection: .display(1), targetFPS: 30, quality: .auto, preferredCodec: .h264)))
        guard case .videoFrame(let first) = try await next(.videoFrame, on: connection) else { throw Failure.unexpected }
        #expect(first.isKeyframe)
        let closer = Task { try? await Task.sleep(for: .seconds(4)); await connection.close() }
        defer { closer.cancel() }
        var resumed: VideoFrame?
        while resumed == nil, let message = try? await connection.receive() {
            if case .videoFrame(let frame) = message { resumed = frame }
        }
        let frame = try #require(resumed, "the picture froze: the lost answer was never written off")
        #expect(frame.isKeyframe)
        await connection.close()
    }

    /// Issue #48: an encoder that fails every frame, or can't be made at all, is replaced a few
    /// times with a growing wait and then the session ends with a reason, instead of the host
    /// re-encoding, or remaking encoders, as fast as it can for as long as the device stays.
    @Test(arguments: [FailingEncoder.Mode.encode, .start])
    func anEncoderThatKeepsFailingEndsTheSessionAfterAFewTries(_ mode: FailingEncoder.Mode) async throws {
        let host = try await TestHost(failingEncoder: mode)
        defer { host.stop() }
        host.trust.trusted.insert(DeviceIdentity.fingerprint(of: TestClient.shared.identity.publicKeyData))
        let (connection, _) = try await TestClient.shared.connect(to: host.port, pairingCode: nil)
        let started = ContinuousClock.now
        try await connection.send(.selectDisplay(SelectDisplay(selection: .display(1), targetFPS: 30, quality: .auto, preferredCodec: .h264)))
        let closer = Task { try? await Task.sleep(for: .seconds(30)); await connection.close() }
        defer { closer.cancel() }
        var goodbye: DisconnectMessage?
        while goodbye == nil, let message = try? await connection.receive() {
            if case .disconnect(let message) = message { goodbye = message }
        }
        let elapsed = ContinuousClock.now - started
        let reason = try #require(goodbye?.reason, "the session never gave up on the encoder")
        #expect(reason.contains("video encoder"))
        let limit = CaptureLifecycle.Timing().encoderFailureLimit
        #expect(host.encoderLedger.made == limit)
        // Waits of 0.5, 1, 2 and 4 s between the encoders, not a spin.
        #expect(elapsed >= .seconds(7) && elapsed < .seconds(20), "took \(elapsed)")
        if mode == .encode {
            #expect(host.encoderLedger.encodes <= limit * VideoPacer.failureLimit)
            // An answer given inside `encode` never leads back into `encode` on the same stack.
            #expect(host.encoderLedger.deepest == 1)
        }
        await connection.close()
        // Nothing is made after the session ended.
        try await Task.sleep(for: .seconds(1))
        #expect(host.encoderLedger.made == limit)
    }

    @Test func aPausedStreamSendsNothingAndTheResumeOpensWithAKeyframe() async throws {
        // The device's app went to the background for a moment and kept the connection: no video
        // goes out while it's away (the synthetic pattern changes every frame, so anything sent
        // would show), the connection still answers pings, and the resume brings a keyframe at once.
        let host = try await TestHost()
        defer { host.stop() }
        host.trust.trusted.insert(DeviceIdentity.fingerprint(of: TestClient.shared.identity.publicKeyData))
        let (connection, result) = try await TestClient.shared.connect(to: host.port, pairingCode: nil)
        #expect(result.capabilities?.streamPause == true)
        try await connection.send(.selectDisplay(SelectDisplay(selection: .display(1), targetFPS: 30, quality: .auto, preferredCodec: .h264)))
        _ = try await next(.videoFrame, on: connection)
        try await connection.send(.streamPause(StreamPause(paused: true)))
        // Frames already on their way may arrive before this pong; none after it.
        try await connection.send(.ping(Ping(sentAtNanos: 0)))
        _ = try await next(.pong, on: connection)
        var framesWhilePaused = 0
        for nanos in 1...4 {
            try await Task.sleep(for: .milliseconds(300))
            try await connection.send(.ping(Ping(sentAtNanos: UInt64(nanos))))
            while let message = try await connection.receive() {
                if message.kind == .videoFrame { framesWhilePaused += 1 }
                if case .pong(let pong) = message, pong.echoNanos == UInt64(nanos) { break }
            }
        }
        #expect(framesWhilePaused == 0, "video went out while the device was away")

        try await connection.send(.streamPause(StreamPause(paused: false)))
        let resumedAt = ContinuousClock.now
        guard case .videoFrame(let first) = try await next(.videoFrame, on: connection) else { throw Failure.unexpected }
        #expect(first.isKeyframe)
        #expect(ContinuousClock.now - resumedAt < .milliseconds(500))
        await connection.close()
    }

    /// The next message of that kind; anything else in between is skipped.
    @Test func aSessionFrozenInsideACallIsEndedFromOutside() async throws {
        // VideoToolbox once never returned from an encoder stop, on the session's actor: the
        // session could no longer end, Disconnect did nothing, and it kept the virtual display
        // as the Mac's main display until Casement Host was quit. A session in that state says
        // nothing within the limit, and `abandon` ends it without its actor.
        let host = try await TestHost(encoderStopFreezes: true)
        defer { host.stop() }
        host.trust.trusted.insert(DeviceIdentity.fingerprint(of: TestClient.shared.identity.publicKeyData))
        let (connection, _) = try await TestClient.shared.connect(to: host.port, pairingCode: nil)
        try await connection.send(.selectDisplay(SelectDisplay(selection: .display(1), targetFPS: 30, quality: .auto, preferredCodec: .h264)))
        _ = try await next(.videoFrame, on: connection)
        let session = try #require(host.liveSessions.first)
        #expect(await session.answers(within: .seconds(2)))
        // Sleep Display stops capture, and with it the encoder, which never returns.
        try await connection.send(.hostCommand(HostCommandMessage(command: .sleepDisplay)))
        try await Task.sleep(for: .milliseconds(500))
        #expect(await session.answers(within: .seconds(1)) == false)
        await session.abandon()
        #expect(host.liveSessions.isEmpty, "the frozen session is still counted")
        // The device hears the connection close instead of waiting on a dead session.
        let closer = Task { try? await Task.sleep(for: .seconds(3)); await connection.close() }
        let closedAt = ContinuousClock.now
        while (try? await connection.receive()) != nil {}
        closer.cancel()
        #expect(ContinuousClock.now - closedAt < .seconds(2))
        // The call returning after all ends the session the usual way, with nothing left to undo.
        host.thawEncoders()
        #expect(await session.answers(within: .seconds(2)))
    }

    private func next(_ kind: MessageKind, on connection: MessageChannel) async throws -> Message {
        while let message = try await connection.receive() {
            if message.kind == kind { return message }
        }
        throw Failure.closed
    }

    enum Failure: Error { case unexpected, closed, timedOut }
}

/// A listener that runs one `HostSession` per connection on a synthetic environment.
final class TestHost: Sendable {
    let trust = MemoryTrust()
    let display: FakeDisplay
    let identity = DeviceIdentity()
    let port: UInt16
    /// The captures the session asked for, and what became of each (shaped hosts only).
    let captures = CaptureLedger()
    /// What the failing encoders (`failingEncoder`) were asked to do.
    let encoderLedger = FailingEncoder.Ledger()
    private let listener: NWListener
    private let sessions = SessionKeeper()
    private let thaw = DispatchSemaphore(value: 0)
    var liveSessions: [HostSession] { sessions.all }
    /// Lets every encoder stop that froze (`encoderStopFreezes`) return.
    func thawEncoders() { for _ in 0 ..< 8 { thaw.signal() } }

    /// `stopDelay`: every capture's first `stop` takes this long, as a real ScreenCaptureKit stop
    /// can. `startDelay`: every capture's `start` takes this long, and a stop before it finishes
    /// finds nothing to stop, as ScreenCaptureKit's does. `frameLimit`: each capture delivers that
    /// many frames and then goes quiet, a still screen. `lostAnswer`: the encoder's answer to the
    /// encode with that number never arrives. `encoderStopFreezes`: an encoder's `stop` doesn't
    /// return until `thawEncoders`.
    init(displayAsleep: Bool = false, prompt: Bool? = nil, captureFailsFor: Duration? = nil, stopDelay: Duration? = nil, startDelay: Duration? = nil,
         frameLimit: Int? = nil, lostAnswer: UInt64? = nil, encoderStopFreezes: Bool = false,
         failingEncoder: FailingEncoder.Mode? = nil,
         unopenableAppName: String? = nil,
         openSearch: (@Sendable () -> HostSearchAction)? = nil,
         makeInputSink: (@Sendable (CGRect, Bool) -> any InputSink)? = nil,
         makeClipboard: (@Sendable () -> any HostClipboard)? = nil) async throws {
        let display = FakeDisplay(asleep: displayAsleep)
        self.display = display
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "HostSessionTests-\(UUID().uuidString)")
        let apps = SyntheticApps()
        var made = SyntheticHostEnvironment.make(hostName: "Test Mac", display: display, fileDestination: {
            FileDestination(directory: folder, configuration: FileTransferConfiguration(receiveDirectory: folder))
        }, captureFailsFor: captureFailsFor, apps: apps, prompt: prompt)
        if let unopenableAppName {
            made.makeWindowSession = { SyntheticWindowSession(apps: apps, picture: nil, unopenableAppName: unopenableAppName) }
        }
        if let openSearch { made.openSearch = openSearch }
        if let makeInputSink { made.makeInputSink = makeInputSink }
        if let makeClipboard { made.makeClipboard = makeClipboard }
        if stopDelay != nil || startDelay != nil || frameLimit != nil {
            made.screen = TestScreen(inner: made.screen, stopDelay: stopDelay, startDelay: startDelay, frameLimit: frameLimit, ledger: captures)
        }
        if let lostAnswer { made.makeVideoEncoder = { LosingEncoder(inner: VideoEncoder(configuration: $0), lostEncodeID: lostAnswer) } }
        if encoderStopFreezes { made.makeVideoEncoder = { [thaw] in FreezingEncoder(inner: VideoEncoder(configuration: $0), thaw: thaw) } }
        if let failingEncoder {
            made.makeVideoEncoder = { [encoderLedger] in FailingEncoder(mode: failingEncoder, configuration: $0, ledger: encoderLedger) }
        }
        let environment = made
        let listener = try NWListener(using: VantageNetwork.tcpParameters(), on: .any)
        let identity = self.identity, trust = self.trust, sessions = self.sessions
        let attachTokens = AttachTokenRegistry<HostSession>()
        let handoff = ScreenHandoff()
        // Set before `start`: a listener started without one fails with EINVAL.
        listener.newConnectionHandler = { connection in
            let channel = MessageChannel(connection: connection)
            let session = HostSession(channel: channel, identity: identity, trust: trust, environment: environment,
                                      peerDescription: "127.0.0.1", peerHost: "127.0.0.1", attachTokens: attachTokens,
                                      onFileChannel: { _ in }, handoff: handoff, onEnded: { sessions.remove($0) })
            sessions.add(session)
            Task {
                do {
                    try await channel.start()
                    guard case .hello(let hello)? = try await channel.receive() else { return await channel.close() }
                    await session.run(hello: hello)
                } catch {
                    await channel.close()
                }
            }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            listener.stateUpdateHandler = { state in
                if case .ready = state {
                    listener.stateUpdateHandler = nil
                    continuation.resume()
                } else if case .failed(let error) = state {
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                }
            }
            listener.start(queue: .global())
        }
        self.listener = listener
        port = listener.port!.rawValue
    }

    func stop() {
        listener.cancel()
    }

    /// The device was removed from the Mac (`HostController.revoke`): its sessions end.
    func removeDevice(_ key: String) async {
        for session in sessions.all { await session.endIfClient(key) }
    }
}

/// A screen whose captures behave like ScreenCaptureKit's in the ways a test needs: a start that
/// takes a while (and a stop before it finishes that finds nothing to stop), a first stop that
/// takes a while (a later stop of the same capture returns at once), a capture that delivers so
/// many frames and then goes quiet. Its captures don't stop themselves when the pretend display
/// sleeps, so only the session's own stop ends them.
nonisolated struct TestScreen: HostScreen {
    let inner: any HostScreen
    var stopDelay: Duration?
    var startDelay: Duration?
    var frameLimit: Int?
    let ledger: CaptureLedger

    var canRestartByDisplayID: Bool { inner.canRestartByDisplayID }
    var canManageVirtualDisplay: Bool { inner.canManageVirtualDisplay }
    func displays() async throws -> [DisplayInfo] { try await inner.displays() }
    func resolve(_ select: SelectDisplay, for holder: ObjectIdentifier) async throws -> DisplayInfo { try await inner.resolve(select, for: holder) }
    func restoreDisplays() async { await inner.restoreDisplays() }
    func sessionEnded(_ holder: ObjectIdentifier) async { await inner.sessionEnded(holder) }

    func makeCapture(for display: DisplayInfo, fps: Int, excludingClientOnThisComputer: Bool) -> any FrameSource {
        let source = TestFrameSource(source: SyntheticFrameSource(pixelWidth: display.pixelWidth, pixelHeight: display.pixelHeight, fps: fps),
                                     stopDelay: stopDelay, startDelay: startDelay, frameLimit: frameLimit, ledger: ledger)
        ledger.record(source)
        return source
    }
}

nonisolated final class TestFrameSource: FrameSource, @unchecked Sendable {
    private let source: SyntheticFrameSource
    private let stopDelay: Duration?
    private let startDelay: Duration?
    private let frameLimit: Int?
    private let ledger: CaptureLedger
    // Addresses can be reused between fully torn-down and replacement sessions.
    private let captureID = UUID()
    private let state = Mutex<(started: Bool, stops: Int, frames: Int)>((false, 0, 0))

    init(source: SyntheticFrameSource, stopDelay: Duration?, startDelay: Duration?, frameLimit: Int?, ledger: CaptureLedger) {
        self.source = source
        self.stopDelay = stopDelay
        self.startDelay = startDelay
        self.frameLimit = frameLimit
        self.ledger = ledger
    }

    var pixelWidth: Int { source.pixelWidth }
    var pixelHeight: Int { source.pixelHeight }

    func start(onFrame: @escaping @Sendable (CapturedFrame) -> Void, onStop: @escaping @Sendable ((any Error)?) -> Void) async throws {
        if let startDelay { try await Task.sleep(for: startDelay) }
        try await source.start(onFrame: { [self] frame in
            let delivered = state.withLock { $0.frames += 1; return $0.frames }
            if let frameLimit, delivered > frameLimit { return }
            onFrame(frame)
        }, onStop: onStop)
        state.withLock { $0.started = true }
        ledger.started(self)
    }

    func updateFPS(_ fps: Int) { source.updateFPS(fps) }
    func refreshFilter() async {}

    func stop() async {
        let (started, first): (Bool, Bool) = state.withLock { counts in
            guard counts.started else { return (false, false) }
            counts.stops += 1
            return (true, counts.stops == 1)
        }
        guard started else { // nothing exists to stop yet, as with ScreenCaptureKit before `startCapture` returns
            ledger.prematureStop(self)
            return
        }
        if first, let stopDelay { try? await Task.sleep(for: stopDelay) }
        await source.stop()
        ledger.stopped(captureID)
    }
}

/// An encoder whose answer to one encode is lost, as a VideoToolbox callback can be under load.
nonisolated final class LosingEncoder: VideoEncoding {
    private let inner: VideoEncoder
    private let lostEncodeID: UInt64

    init(inner: VideoEncoder, lostEncodeID: UInt64) {
        self.inner = inner
        self.lostEncodeID = lostEncodeID
    }

    func start(onOutcome: @escaping @Sendable (VideoEncoder.Outcome) -> Void) async throws {
        let lost = lostEncodeID
        try await inner.start { outcome in
            guard outcome.encodeID != lost else { return }
            onOutcome(outcome)
        }
    }

    func encode(_ pixelBuffer: CVPixelBuffer, ptsNanos: UInt64, forceKeyframe: Bool, encodeID: UInt64) {
        inner.encode(pixelBuffer, ptsNanos: ptsNanos, forceKeyframe: forceKeyframe, encodeID: encodeID)
    }
    func setBitrate(kbps: Int) { inner.setBitrate(kbps: kbps) }
    func setMaxQP(_ maxQP: Int) { inner.setMaxQP(maxQP) }
    func setExpectedFrameRate(_ fps: Int) { inner.setExpectedFrameRate(fps) }
    func stop() { inner.stop() }
}

/// An encoder that never works, as VideoToolbox's doesn't once it has lost its hardware session
/// (issue #48: an M1 MacBook Air in Low Power Mode with an external display). `.start`: the
/// session can't be made (the real `VideoEncoder` asked for a 0 × 0 picture). `.encode`: every
/// frame fails with kVTInvalidSessionErr, answered inside the `encode` call itself, the way
/// VideoToolbox can call its output handler from inside `EncodeFrame`, so any path that encodes
/// again synchronously from an answer would recurse until the stack runs out.
nonisolated final class FailingEncoder: VideoEncoding, @unchecked Sendable {
    enum Mode: Sendable { case start, encode }

    final class Ledger: Sendable {
        private let counts = Mutex((made: 0, encodes: 0, deepest: 0))
        var made: Int { counts.withLock { $0.made } }
        var encodes: Int { counts.withLock { $0.encodes } }
        /// The most `encode` calls ever on one thread's stack at once.
        var deepest: Int { counts.withLock { $0.deepest } }
        func made(_: AnyObject) { counts.withLock { $0.made += 1 } }
        func encode(depth: Int) { counts.withLock { $0.encodes += 1; $0.deepest = max($0.deepest, depth) } }
    }

    private let mode: Mode
    private let configuration: VideoEncoder.Configuration
    private let ledger: Ledger
    private let onOutcome = Mutex<(@Sendable (VideoEncoder.Outcome) -> Void)?>(nil)
    private static let nesting = ThreadNesting()

    init(mode: Mode, configuration: VideoEncoder.Configuration, ledger: Ledger) {
        self.mode = mode
        self.configuration = configuration
        self.ledger = ledger
        ledger.made(self)
    }

    func start(onOutcome: @escaping @Sendable (VideoEncoder.Outcome) -> Void) async throws {
        if mode == .start {
            var refused = configuration
            refused.width = 0
            refused.height = 0
            try await VideoEncoder(configuration: refused).start(onOutcome: onOutcome)
        }
        self.onOutcome.withLock { $0 = onOutcome }
    }

    func encode(_ pixelBuffer: CVPixelBuffer, ptsNanos: UInt64, forceKeyframe: Bool, encodeID: UInt64) {
        let depth = Self.nesting.enter()
        defer { Self.nesting.leave() }
        ledger.encode(depth: depth)
        onOutcome.withLock { $0 }?(.dropped("encoder error -12903", encodeID: encodeID))
    }
    func setBitrate(kbps: Int) {}
    func setMaxQP(_ maxQP: Int) {}
    func setExpectedFrameRate(_ fps: Int) {}
    func stop() { onOutcome.withLock { $0 = nil } }
}

/// How many calls deep the current thread is inside one function.
nonisolated final class ThreadNesting: Sendable {
    private let key: pthread_key_t = {
        var key = pthread_key_t()
        pthread_key_create(&key, nil)
        return key
    }()
    func enter() -> Int {
        let depth = Int(bitPattern: pthread_getspecific(key)) + 1
        pthread_setspecific(key, UnsafeRawPointer(bitPattern: depth))
        return depth
    }
    func leave() {
        let depth = Int(bitPattern: pthread_getspecific(key)) - 1
        pthread_setspecific(key, UnsafeRawPointer(bitPattern: depth))
    }
}

/// An encoder whose `stop` blocks its caller's thread until the test lets it go.
nonisolated final class FreezingEncoder: VideoEncoding {
    private let inner: VideoEncoder
    private let thaw: DispatchSemaphore

    init(inner: VideoEncoder, thaw: DispatchSemaphore) {
        self.inner = inner
        self.thaw = thaw
    }

    func start(onOutcome: @escaping @Sendable (VideoEncoder.Outcome) -> Void) async throws { try await inner.start(onOutcome: onOutcome) }
    func encode(_ pixelBuffer: CVPixelBuffer, ptsNanos: UInt64, forceKeyframe: Bool, encodeID: UInt64) {
        inner.encode(pixelBuffer, ptsNanos: ptsNanos, forceKeyframe: forceKeyframe, encodeID: encodeID)
    }
    func setBitrate(kbps: Int) { inner.setBitrate(kbps: kbps) }
    func setMaxQP(_ maxQP: Int) { inner.setMaxQP(maxQP) }
    func setExpectedFrameRate(_ fps: Int) { inner.setExpectedFrameRate(fps) }
    func stop() {
        thaw.wait()
        inner.stop()
    }
}

/// Which captures a test host made, which finished starting, which the session stopped, and how
/// many stops came before the capture existed.
nonisolated final class CaptureLedger: Sendable {
    struct Counts: Equatable {
        var made = 0
        var started = 0
        var stopped: Set<UUID> = []
        var prematureStops = 0
        var unstopped: Int { made - stopped.count }
        /// Captures that finished starting and haven't been stopped since.
        var running: Int { started - stopped.count }
    }

    private let state = Mutex(Counts())
    var made: Int { state.withLock { $0.made } }
    var started: Int { state.withLock { $0.started } }
    var unstopped: Int { state.withLock { $0.unstopped } }
    var running: Int { state.withLock { $0.running } }
    var prematureStops: Int { state.withLock { $0.prematureStops } }
    func record(_ source: AnyObject) { state.withLock { $0.made += 1 } }
    func started(_ source: AnyObject) { state.withLock { $0.started += 1 } }
    func stopped(_ id: UUID) { state.withLock { _ = $0.stopped.insert(id) } }
    func prematureStop(_ source: AnyObject) { state.withLock { $0.prematureStops += 1 } }

    /// Polls until the counts satisfy `condition`; throws when they don't within `limit`.
    func wait(until condition: @Sendable (Counts) -> Bool, for limit: Duration) async throws {
        let deadline = ContinuousClock.now + limit
        while !state.withLock({ condition($0) }) {
            guard ContinuousClock.now < deadline else { throw HostSessionTests.Failure.timedOut }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}

/// Keeps the sessions alive while the test runs.
nonisolated final class SessionKeeper: Sendable {
    private let sessions = Mutex<[HostSession]>([])
    var all: [HostSession] { sessions.withLock { $0 } }
    func add(_ session: HostSession) { sessions.withLock { $0.append(session) } }
    func remove(_ session: HostSession) { sessions.withLock { $0.removeAll { $0 === session } } }
}

/// Paired devices in memory, with one fixed pairing code.
nonisolated final class MemoryTrust: HostTrust, @unchecked Sendable {
    private let lock = NSLock()
    private var _trusted: Set<String> = []
    var trusted: Set<String> {
        get { lock.withLock { _trusted } }
        set { lock.withLock { _trusted = newValue } }
    }
    var names: [String: String] = [:]
    var code: String? = "246810"

    func isTrusted(_ publicKey: Data) -> Bool { trusted.contains(DeviceIdentity.fingerprint(of: publicKey)) }

    func consumePairingCode(_ code: String) -> PairingCheck {
        lock.withLock {
            guard let active = self.code else { return .unavailable }
            guard active == code else { return .incorrect }
            self.code = nil
            return .accepted
        }
    }

    func trust(_ publicKey: Data, name: String, model: String?) {
        let fingerprint = DeviceIdentity.fingerprint(of: publicKey)
        lock.withLock {
            _trusted.insert(fingerprint)
            names[fingerprint] = name
        }
    }

    func name(ofFingerprint fingerprint: String) -> String? { lock.withLock { names[fingerprint] } }
    func adoptTailnetName(_ name: String, fingerprint: String) { lock.withLock { names[fingerprint] = name } }
}

/// A device: says hello with a nonce, checks the host's signature, signs the screen transcript.
nonisolated final class TestClient: Sendable {
    static let shared = TestClient()
    let identity = DeviceIdentity()

    /// A screen session, or a files-only one (Send Files from the device list).
    func connect(to port: UInt16, pairingCode: String?, filesOnly: Bool = false, name: String = "Test iPad",
                 model: String = "iPad16,6", window: Bool = false, select: SelectDisplay? = nil) async throws -> (MessageChannel, AuthResult) {
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: VantageNetwork.tcpParameters())
        let channel = MessageChannel(connection: connection)
        try await channel.start()
        let nonce = AuthTranscript.randomNonce()
        let hello = filesOnly
            ? Hello(clientName: name, deviceModel: model, appVersion: "1.0", clientPublicKey: identity.publicKeyData,
                    supportedCodecs: [], maxDecodeWidth: 0, maxDecodeHeight: 0, viewport: nil,
                    features: ClientFeatures(fileTransfer: true, filesOnly: true), clientNonce: nonce)
            : Hello(clientName: name, deviceModel: model, appVersion: "1.0", clientPublicKey: identity.publicKeyData,
                    supportedCodecs: [.hevc, .h264], maxDecodeWidth: 4096, maxDecodeHeight: 4096,
                    viewport: Viewport(widthPoints: 1210, heightPoints: 834, scale: 2),
                    features: ClientFeatures(curtain: true, windowSharing: window ? true : nil), clientNonce: nonce)
        try await channel.send(.hello(hello))
        guard case .challenge(let challenge)? = try await channel.receive() else { throw HostSessionTests.Failure.unexpected }
        _ = try HostIdentityCheck.verify(challenge, clientNonce: nonce, clientPublicKey: identity.publicKeyData, expected: nil)
        let signature = try identity.sign(AuthTranscript.clientBytes(clientNonce: nonce, hostNonce: challenge.nonce, hostPublicKey: challenge.hostPublicKey,
                                                                     clientPublicKey: identity.publicKeyData, purpose: AuthPurpose(hello: hello)))
        try await channel.send(.authenticate(Authenticate(signature: signature, pairingCode: pairingCode, selectDisplay: select)))
        guard case .authResult(let result)? = try await channel.receive() else { throw HostSessionTests.Failure.unexpected }
        return (channel, result)
    }
}

/// Records typed text, paste chords, and key presses with timestamps so tests can verify settle delays.
private nonisolated final class RecordingInputSink: InputSink, @unchecked Sendable {
    enum Entry: Sendable {
        case pointer(PointerEvent, ContinuousClock.Instant)
        case scroll(ScrollEvent, ContinuousClock.Instant)
        case text(String, ContinuousClock.Instant)
        case paste(ContinuousClock.Instant)
        case key(KeyEvent, ContinuousClock.Instant)
    }

    private let entries = Mutex<[Entry]>([])
    var recorded: [Entry] { entries.withLock { $0 } }

    func updateDisplayFrame(_ frame: CGRect) {}
    func updateDisplay(id: UInt32, frame: CGRect) {}
    func followPointer() {}
    func handle(_ event: PointerEvent) { entries.withLock { $0.append(.pointer(event, .now)) } }
    func handle(_ event: StylusEvent) {}
    func handle(_ event: TouchEvent) {}
    func handle(_ event: ScrollEvent) { entries.withLock { $0.append(.scroll(event, .now)) } }
    func handle(_ event: KeyEvent) { entries.withLock { $0.append(.key(event, .now)) } }
    func typeText(_ text: String) { entries.withLock { $0.append(.text(text, .now)) } }
    func pressPaste() { entries.withLock { $0.append(.paste(.now)) } }
    func releaseAll() {}
}

private nonisolated final class RecordingClipboard: HostClipboard, @unchecked Sendable {
    var onLocalChange: (@Sendable (ClipboardPayload) -> Void)?
    func start() {}
    func stop() {}
    func currentPayload() -> ClipboardPayload { ClipboardPayload() }
    func apply(_ payload: ClipboardPayload) async -> Bool { true }
    func paste(_ text: String, pressPaste: @escaping @Sendable () -> Void) async { pressPaste() }
}

extension HostSessionTests {
    /// A stream asked for with the sign-in starts without a `selectDisplay`, and input sent behind
    /// the sign-in still lands; a session without a screen leaves it unanswered.
    @Test func aStreamAskedForWithTheSignInStartsAtOnce() async throws {
        let sink = RecordingInputSink()
        let host = try await TestHost(makeInputSink: { _, _ in sink })
        defer { host.stop() }
        host.trust.trusted.insert(DeviceIdentity.fingerprint(of: TestClient.shared.identity.publicKeyData))
        let select = SelectDisplay(selection: .display(1), targetFPS: 30, quality: .auto, preferredCodec: .h264)
        let (files, filesResult) = try await TestClient.shared.connect(to: host.port, pairingCode: nil, filesOnly: true, select: select)
        #expect(filesResult.status == .ok && filesResult.displaySelected == nil)
        await files.close()

        let (connection, result) = try await TestClient.shared.connect(to: host.port, pairingCode: nil, select: select)
        #expect(result.displaySelected == true)
        try await connection.send(.pointerEvent(PointerEvent(action: .move, button: .left, x: 10, y: 10, clickCount: 0, modifiers: [])))
        _ = try await next(.streamConfig, on: connection)
        _ = try await next(.videoFrame, on: connection)
        let deadline = ContinuousClock.now + .seconds(5)
        while sink.recorded.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(sink.recorded.count == 1)
        await connection.close()
    }

    /// A key press arriving right after `textInput` waits for the text (typed or pasted) to settle
    /// before going out, so a HID Return never overtakes CGEvent Unicode text or an Electron paste.
    @Test func keyEventAfterTextInputWaitsForTextToSettle() async throws {
        let sink = RecordingInputSink()
        let host = try await TestHost(makeInputSink: { _, _ in sink }, makeClipboard: { RecordingClipboard() })
        defer { host.stop() }
        host.trust.trusted.insert(DeviceIdentity.fingerprint(of: TestClient.shared.identity.publicKeyData))
        let (connection, _) = try await TestClient.shared.connect(to: host.port, pairingCode: nil)
        try await connection.send(.selectDisplay(SelectDisplay(selection: .display(1), targetFPS: 30, quality: .auto, preferredCodec: .h264)))
        _ = try await next(.videoFrame, on: connection)

        // Short text (typed via CGEvent) followed immediately by Return.
        try await connection.send(.textInput(TextInput(text: "Hi")))
        try await connection.send(.keyEvent(KeyEvent(keyCode: 0x24, isDown: true, modifiers: [])))
        try await connection.send(.keyEvent(KeyEvent(keyCode: 0x24, isDown: false, modifiers: [])))

        // Long text (pasted via clipboard + ⌘V) followed immediately by Return.
        try await connection.send(.textInput(TextInput(text: "This dictation is longer than sixteen units.")))
        try await connection.send(.keyEvent(KeyEvent(keyCode: 0x24, isDown: true, modifiers: [])))
        try await connection.send(.keyEvent(KeyEvent(keyCode: 0x24, isDown: false, modifiers: [])))

        let deadline = ContinuousClock.now + .seconds(5)
        while sink.recorded.count < 6, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let log = sink.recorded
        #expect(log.count == 6)
        guard case .text("Hi", let typedAt) = log[0],
              case .key(let firstReturn, let firstReturnAt) = log[1],
              case .paste(let pastedAt) = log[3],
              case .key(let secondReturn, let secondReturnAt) = log[4] else {
            Issue.record("unexpected injection order: \(log)")
            await connection.close()
            return
        }
        #expect(firstReturn.keyCode == 0x24 && firstReturn.isDown)
        #expect(firstReturnAt - typedAt >= HostSession.typeTextSettleDelay - .milliseconds(15))
        #expect(secondReturn.keyCode == 0x24 && secondReturn.isDown)
        #expect(secondReturnAt - pastedAt >= HostSession.pasteSettleDelay - .milliseconds(15))
        await connection.close()
    }

    /// The other way round (#57): a third-party Japanese keyboard deletes its kana and types the
    /// candidate at once, and text posted right behind a HID Backspace overtook it.
    @Test func textAfterAKeyWaitsForTheKeyToLand() async throws {
        let sink = RecordingInputSink()
        let host = try await TestHost(makeInputSink: { _, _ in sink })
        defer { host.stop() }
        host.trust.trusted.insert(DeviceIdentity.fingerprint(of: TestClient.shared.identity.publicKeyData))
        let (connection, _) = try await TestClient.shared.connect(to: host.port, pairingCode: nil)
        try await connection.send(.selectDisplay(SelectDisplay(selection: .display(1), targetFPS: 30, quality: .auto, preferredCodec: .h264)))
        _ = try await next(.videoFrame, on: connection)

        try await connection.send(.keyEvent(KeyEvent(keyCode: 0x33, isDown: true, modifiers: [])))
        try await connection.send(.keyEvent(KeyEvent(keyCode: 0x33, isDown: false, modifiers: [])))
        try await connection.send(.textInput(TextInput(text: "今日は")))

        let deadline = ContinuousClock.now + .seconds(5)
        while sink.recorded.count < 3, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let log = sink.recorded
        guard log.count == 3, case .key(_, let releasedAt) = log[1], case .text("今日は", let typedAt) = log[2] else {
            Issue.record("unexpected injection order: \(log)")
            await connection.close()
            return
        }
        #expect(typedAt - releasedAt >= HostSession.typeTextSettleDelay - .milliseconds(15))
        await connection.close()
    }

    /// Fast-path inline handling of pointer moves, scrolls, and pings must preserve strict wire
    /// FIFO ordering relative to clicks, releases, keys, and control messages.
    @Test func fastPathInputPreservesStrictFIFOOrderWithClicksAndKeys() async throws {
        let sink = RecordingInputSink()
        let host = try await TestHost(makeInputSink: { _, _ in sink })
        defer { host.stop() }
        host.trust.trusted.insert(DeviceIdentity.fingerprint(of: TestClient.shared.identity.publicKeyData))
        let (connection, _) = try await TestClient.shared.connect(to: host.port, pairingCode: nil)
        try await connection.send(.selectDisplay(SelectDisplay(selection: .display(1), targetFPS: 30, quality: .auto, preferredCodec: .h264)))
        _ = try await next(.videoFrame, on: connection)

        // Back-to-back mixed fast-path (move/scroll/ping) and slow-path (down/up/key) stream.
        try await connection.send(.pointerEvent(PointerEvent(action: .move, button: .left, x: 10, y: 10, clickCount: 0, modifiers: [])))
        try await connection.send(.pointerEvent(PointerEvent(action: .down, button: .left, x: 20, y: 20, clickCount: 1, modifiers: [])))
        try await connection.send(.pointerEvent(PointerEvent(action: .move, button: .left, x: 30, y: 30, clickCount: 0, modifiers: [])))
        try await connection.send(.pointerEvent(PointerEvent(action: .up, button: .left, x: 40, y: 40, clickCount: 1, modifiers: [])))
        try await connection.send(.scrollEvent(ScrollEvent(phase: .changed, momentum: .none, isContinuous: true, deltaX: 0, deltaY: 12, x: 40, y: 40, modifiers: [])))
        try await connection.send(.keyEvent(KeyEvent(keyCode: 0x00, isDown: true, modifiers: [])))
        try await connection.send(.pointerEvent(PointerEvent(action: .move, button: .left, x: 50, y: 50, clickCount: 0, modifiers: [])))
        try await connection.send(.ping(Ping(sentAtNanos: 123_456)))
        guard case .pong(let pong) = try await next(.pong, on: connection) else { throw Failure.unexpected }
        #expect(pong.echoNanos == 123_456)

        let deadline = ContinuousClock.now + .seconds(3)
        while sink.recorded.count < 7, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let log = sink.recorded
        #expect(log.count == 7)
        let labels = log.map { entry -> String in
            switch entry {
            case .pointer(let e, _): "\(e.action):\(Int(e.x))"
            case .scroll: "scroll"
            case .key(let e, _): "key:\(e.keyCode)"
            case .text: "text"
            case .paste: "paste"
            }
        }
        #expect(labels == ["move:10", "down:20", "move:30", "up:40", "scroll", "key:0", "move:50"])
        await connection.close()
    }
}
