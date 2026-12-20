import Foundation
import Network
import Synchronization
import Testing
import VantageCore
@testable import VantageClientLogic

private func listen() async throws -> (NWListener, AsyncStream<MessageChannel>) {
    let listener = try NWListener(using: VantageNetwork.tcpParameters(), on: .any)
    let (stream, streamContinuation) = AsyncStream<MessageChannel>.makeStream()
    listener.newConnectionHandler = { connection in
        streamContinuation.yield(MessageChannel(connection: connection))
    }
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        // Keep watching after ready so cancelling the listener finishes the connection stream
        // instead of leaving an awaiting mock server stuck forever if a test fails or times out.
        let started = Atomic<Bool>(false)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                if !started.exchange(true, ordering: .relaxed) {
                    continuation.resume()
                }
            case .failed(let error):
                streamContinuation.finish()
                if !started.exchange(true, ordering: .relaxed) {
                    continuation.resume(throwing: error)
                }
            case .cancelled:
                streamContinuation.finish()
            default:
                break
            }
        }
        listener.start(queue: .global())
    }
    return (listener, stream)
}

/// Awaits an unstructured mock-server task while propagating Swift Testing's timeout cancellation
/// to both the server task and its listener so a failed or timed-out test never wedges `swift test`.
private func awaitServer<T: Sendable>(_ server: Task<T, any Error>, listener: NWListener) async throws -> T {
    try await withTaskCancellationHandler {
        try await server.value
    } onCancel: {
        server.cancel()
        listener.cancel()
    }
}

private func authenticate(_ channel: MessageChannel, status: AuthStatus, paired: Bool) async throws -> Authenticate {
    try await channel.start()
    guard case .hello(let hello)? = try await channel.receive() else { throw TestFailure.unexpectedMessage }
    let (challenge, pending) = try MockHost.challenge(for: hello, identity: MockHost.identity, hostName: "Test Mac", isPaired: paired)
    try await channel.send(.challenge(challenge))
    guard case .authenticate(let auth)? = try await channel.receive() else { throw TestFailure.unexpectedMessage }
    #expect(hello.clientNonce?.count == 32)
    #expect(MockHost.signatureVerifies(pending, auth))
    try await channel.send(.authResult(AuthResult(status: status)))
    return auth
}

/// What every mock host does with a hello: the real host's admission (`SessionAdmission`, the
/// same module Casement Host runs), answering a challenge the real client accepts and judging
/// the client's signature the way a host does. The mock then sends whatever result its test needs.
enum MockHost {
    /// One key for every mock host, as a real host keeps its own: a reconnection that met another
    /// key would rightly be refused (`ClientSession` pins the key its first connection learned).
    static let identity = DeviceIdentity()

    static func challenge(for hello: Hello, identity: DeviceIdentity, hostName: String, isPaired: Bool, peerTailnetName: String? = nil,
                          hostPlatform: HostPlatform? = nil) throws -> (Challenge, SessionAdmission.Pending) {
        guard case .challenged(let challenge, let pending) = try SessionAdmission.begin(hello: hello, identity: identity, hostName: hostName,
                                                                                         platform: hostPlatform, isPaired: isPaired,
                                                                                         peerTailnetName: { peerTailnetName }) else {
            throw TestFailure.unexpectedMessage
        }
        return (challenge, pending)
    }

    /// Whether the client's signature passes the host's check (a device not yet paired passes it
    /// too; the mock then answers with whatever pairing result its test wants).
    static func signatureVerifies(_ pending: SessionAdmission.Pending, _ auth: Authenticate) -> Bool {
        if case .refused(let result, _) = pending.finish(auth, pairing: NoCodeShown()), result.status == .badSignature { false } else { true }
    }

    private final class NoCodeShown: PairingAuthority {
        func isTrusted(_ publicKey: Data) -> Bool { false }
        func consumePairingCode(_ code: String) -> PairingCheck { .unavailable }
        func trust(_ publicKey: Data, name: String, model: String?) {}
    }
}

private enum TestFailure: Error { case unexpectedMessage, timedOut }

@MainActor
private func eventually(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition() {
        guard ContinuousClock.now < deadline else { throw TestFailure.timedOut }
        try await Task.sleep(for: .milliseconds(20))
    }
}

@Suite(.timeLimit(.minutes(1)))
struct ClientSessionTests {
    @Test @MainActor func pairingRemainsVisibleAndAcceptsRetry() async throws {
        let (listener, channels) = try await listen()
        defer { listener.cancel() }
        let server = Task {
            var iterator = channels.makeAsyncIterator()
            for status in [AuthStatus.pairingRequired, .badPairingCode, .ok] {
                let channel = try #require(await iterator.next())
                let auth = try await authenticate(channel, status: status, paired: false)
                if status == .ok {
                    #expect(auth.pairingCode == "246810")
                    guard case .selectDisplay? = try await channel.receive() else { throw TestFailure.unexpectedMessage }
                }
                await channel.close()
            }
        }
        let session = ClientSession(identity: DeviceIdentity())
        defer { session.disconnect() }
        // A pasted host:port must reach the real pairing flow, including old saved entries.
        let device = SavedDevice(name: "Test Mac", host: "127.0.0.1:\(listener.port!.rawValue)")
        let viewport = Viewport(widthPoints: 800, heightPoints: 600, scale: 2)
        session.connect(to: device, viewport: viewport)
        try await eventually { session.state == .pairingRequired }
        try await Task.sleep(for: .milliseconds(100))
        #expect(session.state == .pairingRequired)
        #expect(session.pairingError == nil)
        session.connect(to: device, viewport: viewport, pairingCode: "000000")
        try await eventually { session.state == .pairingRequired }
        #expect(session.pairingError?.contains("Incorrect pairing code") == true)
        session.connect(to: device, viewport: viewport, pairingCode: "246810")
        #expect(session.pairingError == nil)
        try await server.value
    }

    @Test @MainActor func requestsVideoAgainAfterConnectionDrops() async throws {
        let (listener, channels) = try await listen()
        defer { listener.cancel() }
        let server = Task {
            var iterator = channels.makeAsyncIterator()
            for _ in 0..<2 {
                let channel = try #require(await iterator.next())
                _ = try await authenticate(channel, status: .ok, paired: true)
                guard case .selectDisplay(let selection)? = try await channel.receive() else { throw TestFailure.unexpectedMessage }
                if case .fitViewport(let viewport) = selection.selection {
                    #expect(viewport.widthPoints == 800)
                    #expect(viewport.heightPoints == 600)
                } else { Issue.record("Expected viewport selection") }
                await channel.close()
            }
        }
        let session = ClientSession(identity: DeviceIdentity())
        defer { session.disconnect() }
        session.connect(to: SavedDevice(name: "Test Mac", host: "127.0.0.1", port: listener.port!.rawValue),
                        viewport: Viewport(widthPoints: 800, heightPoints: 600, scale: 2))
        try await server.value
    }

    /// Another device took the screen over: the session stops there, nothing reconnects (not even
    /// coming back to the app), and connecting again (Use Here) takes it back.
    @Test @MainActor func aHandoffStopsTheSessionUntilUseHere() async throws {
        let (listener, channels) = try await listen()
        defer { listener.cancel() }
        let connections = Mutex(0)
        let server = Task { () -> MessageChannel in
            var iterator = channels.makeAsyncIterator()
            let first = try #require(await iterator.next())
            connections.withLock { $0 += 1 }
            _ = try await authenticate(first, status: .ok, paired: true)
            guard case .selectDisplay? = try await first.receive() else { throw TestFailure.unexpectedMessage }
            try await first.send(.disconnect(DisconnectMessage(reason: "Now on iPhone.", movedToName: "iPhone", movedToModel: "iPhone18,1")))
            let second = try #require(await iterator.next())
            connections.withLock { $0 += 1 }
            _ = try await authenticate(second, status: .ok, paired: true)
            guard case .selectDisplay? = try await second.receive() else { throw TestFailure.unexpectedMessage }
            return second
        }
        let session = ClientSession(identity: DeviceIdentity())
        session.reconnectDelay = { _ in .milliseconds(20) }
        defer { session.disconnect() }
        let device = SavedDevice(name: "Test Mac", host: "127.0.0.1", port: listener.port!.rawValue)
        let viewport = Viewport(widthPoints: 800, heightPoints: 600, scale: 2)
        session.connect(to: device, viewport: viewport)
        let handoff = SessionHandoff(name: "iPhone", model: "iPhone18,1")
        try await eventually { session.state == .handedOff(handoff) }
        #expect(handoff.deviceName == "your iPhone")
        session.retryNow() // coming back to the app
        try await Task.sleep(for: .milliseconds(400))
        #expect(session.state == .handedOff(handoff))
        #expect(connections.withLock { $0 } == 1)

        session.connect(to: device, viewport: viewport) // Use Here
        try await eventually { session.state == .connected }
        #expect(connections.withLock { $0 } == 2)
        await (try server.value).close()
    }

    @Test @MainActor func disconnectCancelsPendingHandshake() async throws {
        let (listener, channels) = try await listen()
        defer { listener.cancel() }
        let session = ClientSession(identity: DeviceIdentity())
        session.connect(to: SavedDevice(name: "Test Mac", host: "127.0.0.1", port: listener.port!.rawValue),
                        viewport: Viewport(widthPoints: 800, heightPoints: 600, scale: 2))
        var iterator = channels.makeAsyncIterator()
        let channel = try #require(await iterator.next())
        try await channel.start()
        guard case .hello? = try await channel.receive() else { throw TestFailure.unexpectedMessage }
        session.disconnect()
        let end = try await channel.receive()
        #expect(end == nil)
        try await Task.sleep(for: .milliseconds(100))
        #expect(session.state == .idle)
        await channel.close()
    }
}

@Suite(.timeLimit(.minutes(1)))
struct SessionLifecycleTests {
    @Test @MainActor func returningFromBackgroundCreatesFreshStream() async throws {
        let (listener, channels) = try await listen()
        defer { listener.cancel() }
        let server = Task {
            var iterator = channels.makeAsyncIterator()
            for _ in 0..<2 {
                let channel = try #require(await iterator.next())
                _ = try await authenticate(channel, status: .ok, paired: true)
                guard case .selectDisplay? = try await channel.receive() else { throw TestFailure.unexpectedMessage }
                #expect(try await channel.receive() == nil)
            }
        }
        let session = ClientSession(identity: DeviceIdentity())
        defer { session.disconnect() }
        session.connect(to: SavedDevice(name: "Test", host: "127.0.0.1", port: listener.port!.rawValue),
                        viewport: Viewport(widthPoints: 800, heightPoints: 600, scale: 2))
        try await eventually { session.state == .connected }
        session.suspendForBackground()
        #expect(session.state == .suspended)
        session.retryNow()
        try await eventually { session.state == .connected }
        session.disconnect()
        session.retryNow()
        #expect(session.state == .idle)
        try await server.value
    }

    @Test @MainActor func backgroundPreservesPairingPrompt() async throws {
        let (listener, channels) = try await listen()
        defer { listener.cancel() }
        let server = Task {
            var iterator = channels.makeAsyncIterator()
            let channel = try #require(await iterator.next())
            _ = try await authenticate(channel, status: .badPairingCode, paired: false)
            await channel.close()
        }
        let session = ClientSession(identity: DeviceIdentity())
        defer { session.disconnect() }
        session.connect(to: SavedDevice(name: "Test", host: "127.0.0.1", port: listener.port!.rawValue),
                        viewport: Viewport(widthPoints: 800, heightPoints: 600, scale: 2), pairingCode: "000000")
        try await eventually { session.state == .pairingRequired }
        session.suspendForBackground()
        session.retryNow()
        #expect(session.state == .pairingRequired)
        #expect(session.pairingError != nil)
        try await server.value
    }

    @Test @MainActor func availabilityAuthenticatesWithoutStartingVideo() async throws {
        for expected in [HostAvailability.ready, .needsPermission, .pairingRequired, .online] {
            let (listener, channels) = try await listen()
            defer { listener.cancel() }
            let server = Task {
                var iterator = channels.makeAsyncIterator()
                let channel = try #require(await iterator.next())
                try await channel.start()
                guard case .hello(let hello)? = try await channel.receive() else { throw TestFailure.unexpectedMessage }
                #expect(hello.isReadinessProbe == true)
                let identity = DeviceIdentity()
                let (challenge, pending) = try MockHost.challenge(for: hello, identity: identity, hostName: "Test", isPaired: expected != .pairingRequired)
                try await channel.send(.challenge(challenge))
                guard case .authenticate(let auth)? = try await channel.receive() else { throw TestFailure.unexpectedMessage }
                #expect(auth.pairingCode == nil)
                #expect(pending.kind == .availabilityCheck && MockHost.signatureVerifies(pending, auth))
                // A probe's signature is good for a probe only.
                #expect(!AuthTranscript.verifyClient(signature: auth.signature, clientNonce: hello.clientNonce ?? Data(), hostNonce: challenge.nonce,
                                                     hostPublicKey: identity.publicKeyData, clientPublicKey: hello.clientPublicKey, purpose: .screen))
                try await channel.send(.authResult(AuthResult(status: expected == .pairingRequired ? .pairingRequired : .ok,
                    readiness: expected == .online ? nil : HostReadiness(screenRecordingGranted: true,
                        accessibilityGranted: expected != .needsPermission))))
                #expect(try await channel.receive() == nil) // Probe closes instead of selecting a display.
            }
            let result = await HostAvailabilityProbe.check(SavedDevice(name: "Test", host: "127.0.0.1", port: listener.port!.rawValue), identity: DeviceIdentity())
            #expect(result == expected)
            guard result == expected else {
                server.cancel()
                listener.cancel()
                continue
            }
            try await awaitServer(server, listener: listener)
        }
    }

    @Test @MainActor func sessionAndProbeLearnTheHostsPlatform() async throws {
        let (listener, channels) = try await listen()
        defer { listener.cancel() }
        let (asked, askedContinuation) = AsyncStream<Void>.makeStream()
        let server = Task {
            var iterator = channels.makeAsyncIterator()
            // The probe: the challenge alone says what the host runs.
            let probe = try #require(await iterator.next())
            try await probe.start()
            guard case .hello(let probeHello)? = try await probe.receive() else { throw TestFailure.unexpectedMessage }
            try await probe.send(.challenge(MockHost.challenge(for: probeHello, identity: DeviceIdentity(), hostName: "Desk PC", isPaired: true,
                                                               hostPlatform: .windows).0))
            guard case .authenticate? = try await probe.receive() else { throw TestFailure.unexpectedMessage }
            try await probe.send(.authResult(AuthResult(status: .ok)))
            _ = try await probe.receive()
            await probe.close()

            // The session: known from the challenge, before authenticating.
            let channel = try #require(await iterator.next())
            try await channel.start()
            guard case .hello(let hello)? = try await channel.receive() else { throw TestFailure.unexpectedMessage }
            try await channel.send(.challenge(MockHost.challenge(for: hello, identity: DeviceIdentity(), hostName: "Desk PC", isPaired: true,
                                                                 hostPlatform: .windows).0))
            guard case .authenticate? = try await channel.receive() else { throw TestFailure.unexpectedMessage }
            try await channel.send(.authResult(AuthResult(status: .ok, capabilities: HostCapabilities(codecs: [.hevc],
                canManageVirtualDisplay: false, clipboard: true, maxFPS: 60, platform: .windows))))
            guard case .selectDisplay? = try await channel.receive() else { throw TestFailure.unexpectedMessage }
            askedContinuation.finish()
            while try await channel.receive() != nil {}
            await channel.close()
        }
        let device = SavedDevice(name: "Desk PC", host: "127.0.0.1", port: listener.port!.rawValue)
        let probed = await HostAvailabilityProbe.probe(device, identity: DeviceIdentity())
        #expect(probed.availability == .online)
        #expect(probed.platform == .windows)

        let session = ClientSession(identity: DeviceIdentity())
        defer { session.disconnect() }
        #expect(session.hostPlatform == nil)
        session.connect(to: device, viewport: Viewport(widthPoints: 800, heightPoints: 600, scale: 2))
        try await eventually { session.capabilities != nil }
        #expect(session.hostPlatform == .windows)
        // Capabilities arrive just before the stream request goes out: leave only once it has.
        for await _ in asked {}
        session.disconnect()
        try await server.value
    }

    @Test @MainActor func olderHostsLeaveThePlatformUnknown() async throws {
        let (listener, channels) = try await listen()
        defer { listener.cancel() }
        let server = Task {
            var iterator = channels.makeAsyncIterator()
            let channel = try #require(await iterator.next())
            _ = try await authenticate(channel, status: .ok, paired: true)
            guard case .selectDisplay? = try await channel.receive() else { throw TestFailure.unexpectedMessage }
            // Stay up until the client leaves, so the session stays connected while it's checked.
            while try await channel.receive() != nil {}
            await channel.close()
        }
        let session = ClientSession(identity: DeviceIdentity())
        defer { session.disconnect() }
        session.connect(to: SavedDevice(name: "Test Mac", host: "127.0.0.1", port: listener.port!.rawValue),
                        viewport: Viewport(widthPoints: 800, heightPoints: 600, scale: 2))
        try await eventually { session.state == .connected }
        #expect(session.hostPlatform == nil)
        session.disconnect()
        try await server.value
    }

    @Test @MainActor func silentHostProbeTimesOutAndClosesSocket() async throws {
        let (listener, channels) = try await listen()
        defer { listener.cancel() }
        let server = Task {
            var iterator = channels.makeAsyncIterator()
            let channel = try #require(await iterator.next())
            try await channel.start()
            guard case .hello? = try await channel.receive() else { throw TestFailure.unexpectedMessage }
            #expect(try await channel.receive() == nil)
        }
        // The deadline also covers connecting and sending hello. Use the real probe budget so
        // a busy runner reaches the silent-host wait before the timer closes the socket.
        let result = await HostAvailabilityProbe.check(SavedDevice(name: "Test", host: "127.0.0.1", port: listener.port!.rawValue),
                                                       identity: DeviceIdentity())
        #expect(result == .unavailable)
        try await server.value
    }

    /// Security: a pairing link may replace a computer's changed identity only once the computer
    /// proves the link's key and its secret. A wrong secret leaves the saved identity as it was.
    @Test @MainActor func aPairingLinkReplacesAChangedIdentityOnlyOnceItProvesItsSecret() async throws {
        for secretIsRight in [true, false] {
            let (listener, channels) = try await listen()
            defer { listener.cancel() }
            let reinstalled = DeviceIdentity()
            let link = PairingLink(hostPublicKey: reinstalled.publicKeyData, id: Data(repeating: 7, count: 8),
                                   secret: Data(repeating: 9, count: 32), name: "Studio", platform: .macOS,
                                   port: listener.port!.rawValue)
            let server = Task {
                var iterator = channels.makeAsyncIterator()
                let channel = try #require(await iterator.next())
                try await channel.start()
                guard case .hello(let hello)? = try await channel.receive() else { throw TestFailure.unexpectedMessage }
                #expect(hello.pairingLink == link.id)
                guard case .challenged(let challenge, let pending) = try SessionAdmission.begin(
                    hello: hello, identity: reinstalled, hostName: "Studio", platform: .macOS, isPaired: false) else {
                    throw TestFailure.unexpectedMessage
                }
                try await channel.send(.challenge(challenge))
                guard case .authenticate(let auth)? = try await channel.receive() else { throw TestFailure.unexpectedMessage }
                let shown = ShownLink(id: link.id, secret: secretIsRight ? link.secret : Data(repeating: 1, count: 32))
                switch pending.finish(auth, pairing: shown) {
                case .admitted: try await channel.send(.authResult(AuthResult(status: .ok)))
                case .refused(let result, _): try await channel.send(.authResult(result))
                }
                while try await channel.receive() != nil {}
                await channel.close()
            }
            let saved = SavedDevice(name: "Studio", host: "127.0.0.1", port: listener.port!.rawValue,
                                    hostPublicKey: DeviceIdentity().publicKeyData)
            PairingLinkInbox.shared.remember(link, for: saved.id, replacesIdentity: true)
            let session = ClientSession(identity: DeviceIdentity())
            session.connect(to: saved, viewport: Viewport(widthPoints: 800, heightPoints: 600, scale: 2))
            if secretIsRight {
                try await eventually { session.state == .connected }
                #expect(session.replacedHostKey == reinstalled.publicKeyData)
            } else {
                try await eventually { if case .failed = session.state { true } else { false } }
                #expect(session.replacedHostKey == nil)
            }
            #expect(PairingLinkInbox.shared.link(for: saved.id) == nil) // spent either way
            session.disconnect()
            try await server.value
        }
    }

    /// Security: a reconnection in the same session must meet the key the first connection learned.
    @Test @MainActor func aReconnectionThatMeetsAnotherKeyIsRefused() async throws {
        let (listener, channels) = try await listen()
        defer { listener.cancel() }
        let server = Task {
            var iterator = channels.makeAsyncIterator()
            for identity in [DeviceIdentity(), DeviceIdentity()] {
                let channel = try #require(await iterator.next())
                try await channel.start()
                guard case .hello(let hello)? = try await channel.receive() else { throw TestFailure.unexpectedMessage }
                try await channel.send(.challenge(MockHost.challenge(for: hello, identity: identity, hostName: "Test Mac", isPaired: true).0))
                guard case .authenticate? = try await channel.receive() else { continue } // the second never signs
                try await channel.send(.authResult(AuthResult(status: .ok)))
                _ = try await channel.receive() // the stream request, then drop it
                await channel.close()
            }
        }
        let session = ClientSession(identity: DeviceIdentity())
        defer { session.disconnect() }
        session.connect(to: SavedDevice(name: "Test Mac", host: "127.0.0.1", port: listener.port!.rawValue),
                        viewport: Viewport(widthPoints: 800, heightPoints: 600, scale: 2))
        try await eventually { session.refusal == .identityChanged }
        try await server.value
    }

    /// Security and honesty: a computer that proves another identity at its private address, while
    /// its saved (Tailscale) address doesn't answer, is refused as identity changed. Before
    /// 2026-11-29 that route's failure only meant "try the next route", so the session said "isn't
    /// answering" and tried 40 times, and the identity-changed card never offered its way out.
    @Test @MainActor func anIdentityChangeAtThePrivateAddressIsRefusedAsSuch() async throws {
        let (listener, channels) = try await listen()
        defer { listener.cancel() }
        let reinstalled = DeviceIdentity()
        let server = Task {
            for await channel in channels {
                try await channel.start()
                guard case .hello(let hello)? = try await channel.receive() else { throw TestFailure.unexpectedMessage }
                try await channel.send(.challenge(MockHost.challenge(for: hello, identity: reinstalled, hostName: "Test Mac", isPaired: true).0))
                _ = try? await channel.receive() // never signs: the key isn't the one on record
                await channel.close()
            }
        }
        defer { server.cancel() }
        var device = SavedDevice(name: "Test Mac", host: "127.0.0.1", port: 1) // nothing listens there
        device.privateAddress = "127.0.0.1:\(listener.port!.rawValue)"
        device.hostPublicKey = DeviceIdentity().publicKeyData // the identity before the reinstall
        let session = ClientSession(identity: DeviceIdentity())
        session.reconnectDelay = { _ in .milliseconds(50) }
        defer { session.disconnect() }
        session.connect(to: device, viewport: Viewport(widthPoints: 800, heightPoints: 600, scale: 2))
        try await eventually { session.refusal == .identityChanged }
        guard case .failed = session.state else { Issue.record("still trying: \(session.state)"); return }
    }

    /// Security: a computer added at a new address that proves the identity of a computer already
    /// saved gets no signature. Inside Tailscale it could otherwise hand this device's sign-in on
    /// to that computer and be let in there as this device.
    @Test @MainActor func aNewComputerProvingASavedComputersIdentityGetsNoSignature() async throws {
        let (listener, channels) = try await listen()
        defer { listener.cancel() }
        let studio = DeviceIdentity()
        let signed = Mutex(false)
        let server = Task {
            for await channel in channels {
                try await channel.start()
                guard case .hello(let hello)? = try await channel.receive() else { throw TestFailure.unexpectedMessage }
                try await channel.send(.challenge(MockHost.challenge(for: hello, identity: studio, hostName: "Studio", isPaired: true).0))
                if case .authenticate? = try? await channel.receive() { signed.withLock { $0 = true } }
                await channel.close()
            }
        }
        defer { server.cancel() }
        var saved = SavedDevice(name: "Studio", host: "studio.tail1234.ts.net", port: 47820)
        saved.hostPublicKey = studio.publicKeyData
        SavedIdentities.shared.update([saved])
        defer { SavedIdentities.shared.update([]) }
        let added = SavedDevice(name: "Den PC", host: "127.0.0.1", port: listener.port!.rawValue)
        let session = ClientSession(identity: DeviceIdentity())
        session.reconnectDelay = { _ in .milliseconds(50) }
        defer { session.disconnect() }
        session.connect(to: added, viewport: Viewport(widthPoints: 800, heightPoints: 600, scale: 2))
        try await eventually { if case .failed = session.state { true } else { false } }
        guard case .failed(let message) = session.state else { return }
        #expect(message.contains("answered as Studio"))
        #expect(!signed.withLock { $0 } && session.hostPublicKey == nil)
    }

    @Test @MainActor func explicitDisconnectSendsGoodbyeWhileBackgroundSuspendDoesNot() async throws {
        let (listener, channels) = try await listen()
        defer { listener.cancel() }

        let receivedDisconnects = Mutex<[String]>([])
        let server = Task {
            for await channel in channels {
                _ = try await authenticate(channel, status: .ok, paired: true)
                while let message = try await channel.receive() {
                    if case .disconnect(let goodbye) = message {
                        receivedDisconnects.withLock { $0.append(goodbye.reason) }
                        break
                    }
                }
                await channel.close()
            }
        }
        defer { server.cancel() }

        let device = SavedDevice(name: "Test Mac", host: "127.0.0.1", port: listener.port!.rawValue)
        let session = ClientSession(identity: DeviceIdentity())
        session.reconnectDelay = { _ in .milliseconds(50) }

        // Background suspend must NOT send `.disconnect` (preserves host's 60 s reconnect grace).
        session.connect(to: device, viewport: Viewport(widthPoints: 800, heightPoints: 600, scale: 2))
        try await eventually { session.state == .connected }
        session.suspendForBackground()
        try await Task.sleep(for: .milliseconds(100))
        #expect(receivedDisconnects.withLock { $0 }.isEmpty)

        // Explicit disconnect MUST send `.disconnect`.
        session.connect(to: device, viewport: Viewport(widthPoints: 800, heightPoints: 600, scale: 2))
        try await eventually { session.state == .connected }
        session.disconnect(endingSession: true)
        try await eventually { receivedDisconnects.withLock { $0 }.count == 1 }
        #expect(receivedDisconnects.withLock { $0 } == ["closed"])
    }

    @Test @MainActor func explicitDisconnectWhileHeldInBackgroundStillSendsGoodbye() async throws {
        let (listener, channels) = try await listen()
        defer { listener.cancel() }

        let receivedDisconnects = Mutex<[String]>([])
        let server = Task {
            for await channel in channels {
                _ = try await authenticate(channel, status: .ok, paired: true)
                while let message = try await channel.receive() {
                    if case .disconnect(let goodbye) = message {
                        receivedDisconnects.withLock { $0.append(goodbye.reason) }
                        break
                    }
                }
                await channel.close()
            }
        }
        defer { server.cancel() }

        let device = SavedDevice(name: "Test Mac", host: "127.0.0.1", port: listener.port!.rawValue)
        let session = ClientSession(identity: DeviceIdentity())
        session.connect(to: device, viewport: Viewport(widthPoints: 800, heightPoints: 600, scale: 2))
        try await eventually { session.state == .connected }
        #expect(session.holdForBackground())
        session.disconnect(endingSession: true)
        try await eventually { receivedDisconnects.withLock { $0 }.count == 1 }
        #expect(receivedDisconnects.withLock { $0 } == ["closed"])
    }

    /// The live pairing link a host shows, judged as `TrustStore` does.
    private final class ShownLink: PairingAuthority, @unchecked Sendable {
        let id: Data, secret: Data
        init(id: Data, secret: Data) { self.id = id; self.secret = secret }
        func isTrusted(_ publicKey: Data) -> Bool { false }
        func consumePairingCode(_ code: String) -> PairingCheck { .unavailable }
        func trust(_ publicKey: Data, name: String, model: String?) {}
        func pairingLinkStatus(id: Data) -> PairingCheck { id == self.id ? .accepted : .unavailable }
        func consumePairingProof(_ proof: Data, linkID: Data, clientBytes: Data) -> PairingCheck {
            guard linkID == id else { return .unavailable }
            return proof == PairingLink.proof(secret: secret, id: id, clientBytes: clientBytes) ? .accepted : .incorrect
        }
    }
}
