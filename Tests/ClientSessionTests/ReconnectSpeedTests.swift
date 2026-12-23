import Foundation
import Network
import Testing
import VantageCore
@testable import VantageClientLogic

/// How soon a lost connection is made again, and what a changing network does to one: quick after
/// a session that had been running, at once when the network returns, and never dropped only
/// because the network changed.
@Suite(.timeLimit(.minutes(1)))
struct ReconnectSpeedTests {
    private enum Failure: Error { case unexpected, timedOut }

    /// A paired host that signs every connection in, says it's fine, then answers pings or not.
    @MainActor private final class Host {
        let listener: NWListener
        private(set) var channels: [MessageChannel] = []
        var answersPings = true

        init() throws { listener = try NWListener(using: VantageNetwork.tcpParameters(), on: .any) }

        func start() async throws -> SavedDevice {
            let (stream, continuation) = AsyncStream<MessageChannel>.makeStream()
            listener.newConnectionHandler = { continuation.yield(MessageChannel(connection: $0)) }
            listener.start(queue: .global())
            Task { for await channel in stream { Task { try? await self.serve(channel) } } }
            let deadline = ContinuousClock.now + .seconds(10)
            while listener.port?.rawValue ?? 0 == 0 {
                guard .now < deadline else { throw Failure.timedOut }
                try await Task.sleep(for: .milliseconds(10))
            }
            return SavedDevice(name: "Test Mac", host: "127.0.0.1", port: listener.port!.rawValue)
        }

        private func serve(_ channel: MessageChannel) async throws {
            try await channel.start()
            guard case .hello(let hello)? = try await channel.receive() else { throw Failure.unexpected }
            try await channel.send(.challenge(MockHost.challenge(for: hello, identity: MockHost.identity, hostName: "Test Mac", isPaired: true).0))
            guard case .authenticate? = try await channel.receive() else { throw Failure.unexpected }
            try await channel.send(.authResult(AuthResult(status: .ok)))
            try await channel.send(.hostStatus(HostStatus(isScreenLocked: false, isSecureInputActive: false, inputPath: .native)))
            channels.append(channel)
            while let message = try await channel.receive() {
                if case .ping(let ping) = message, answersPings { try await channel.send(.pong(Pong(echoNanos: ping.sentAtNanos))) }
            }
        }
    }

    @MainActor private static func eventually(within limit: Duration = .seconds(10), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + limit
        while !condition() {
            guard ContinuousClock.now < deadline else { throw Failure.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor private static func session() -> ClientSession {
        let session = ClientSession(identity: DeviceIdentity())
        session.reconnectDelay = { _ in .seconds(600) } // only the paths under test reconnect in time
        return session
    }
    private static let viewport = Viewport(widthPoints: 800, heightPoints: 600, scale: 2)

    @Test @MainActor func onlyASessionThatHadBeenRunningReconnectsAtOnce() async throws {
        let host = try Host()
        defer { host.listener.cancel() }
        let session = Self.session()
        defer { session.disconnect() }
        session.connect(to: try await host.start(), viewport: Self.viewport)
        try await Self.eventually { session.state == .connected && host.channels.count == 1 }
        await host.channels[0].close() // under `healthyAfter`: the backoff holds
        try await Self.eventually { session.state == .reconnecting }
        try await Task.sleep(for: .milliseconds(600))
        #expect(host.channels.count == 1 && session.state == .reconnecting)

        session.healthyAfter = .milliseconds(50)
        session.retryNow()
        try await Self.eventually { session.state == .connected && host.channels.count == 2 }
        try await Task.sleep(for: .milliseconds(200))
        await host.channels[1].close()
        try await Self.eventually { session.state == .connected && host.channels.count == 3 }
    }

    /// A paired device asks for its stream with the sign-in. A host that says it took that isn't
    /// asked again (only for something else); one that doesn't say so gets the same request after.
    @Test(arguments: [true, false]) @MainActor func theStreamIsAskedForWithTheSignIn(hostTakesIt: Bool) async throws {
        let listener = try NWListener(using: VantageNetwork.tcpParameters(), on: .any)
        defer { listener.cancel() }
        let (stream, continuation) = AsyncStream<MessageChannel>.makeStream()
        listener.newConnectionHandler = { continuation.yield(MessageChannel(connection: $0)) }
        listener.start(queue: .global())
        try await Self.eventually { listener.port?.rawValue ?? 0 != 0 }
        let session = Self.session()
        defer { session.disconnect() }
        session.connect(to: SavedDevice(name: "Test Mac", host: "127.0.0.1", port: listener.port!.rawValue), viewport: Self.viewport)

        var connections = stream.makeAsyncIterator()
        guard let channel = await connections.next() else { throw Failure.unexpected }
        try await channel.start()
        guard case .hello(let hello)? = try await channel.receive() else { throw Failure.unexpected }
        try await channel.send(.challenge(MockHost.challenge(for: hello, identity: MockHost.identity, hostName: "Test Mac", isPaired: true).0))
        guard case .authenticate(let auth)? = try await channel.receive() else { throw Failure.unexpected }
        #expect(auth.selectDisplay?.selection == .fitViewport(Self.viewport))
        try await channel.send(.authResult(AuthResult(status: .ok, displaySelected: hostTakesIt ? true : nil)))
        try await Self.eventually { session.state == .connected }
        #expect(!session.isAwaitingFittedStream)
        session.setQuality(.text)
        var asked: [SelectDisplay] = []
        while asked.last?.quality != .text, let message = try await channel.receive() {
            if case .selectDisplay(let select) = message { asked.append(select) }
        }
        #expect(asked.count == (hostTakesIt ? 1 : 2))
        if !hostTakesIt { #expect(asked.first == auth.selectDisplay) }
    }

    @Test @MainActor func aReturningNetworkReconnectsAtOnceButNeverSpins() async throws {
        let host = try Host()
        defer { host.listener.cancel() }
        let session = Self.session()
        session.pathRetrySpacing = .seconds(1)
        defer { session.disconnect() }
        session.connect(to: try await host.start(), viewport: Self.viewport)
        try await Self.eventually { session.state == .connected && host.channels.count == 1 }
        await host.channels[0].close()
        try await Self.eventually { session.state == .reconnecting }
        session.networkPathChanged(isUsable: false)
        #expect(session.state == .reconnecting)
        session.networkPathChanged(isUsable: true)
        try await Self.eventually { session.state == .connected && host.channels.count == 2 }

        // Dropped again straight away while the network flaps: one more try, when the spacing ends.
        let first = ContinuousClock.now
        await host.channels[1].close()
        try await Self.eventually { session.state == .reconnecting }
        for _ in 0 ..< 5 { session.networkPathChanged(isUsable: true) }
        #expect(session.state == .reconnecting)
        try await Self.eventually { session.state == .connected && host.channels.count == 3 }
        #expect(first.duration(to: .now) > .milliseconds(300))
    }

    @Test @MainActor func aNetworkChangeDropsOnlyARouteThatCarriesNothing() async throws {
        let host = try Host()
        defer { host.listener.cancel() }
        let session = Self.session()
        session.healthyAfter = .zero
        session.routeCheckLimit = .milliseconds(400)
        defer { session.disconnect() }
        session.connect(to: try await host.start(), viewport: Self.viewport)
        try await Self.eventually { session.state == .connected && session.hostStatus != nil && host.channels.count == 1 }
        session.networkPathChanged(isUsable: true)
        try await Task.sleep(for: .seconds(1))
        #expect(session.state == .connected && host.channels.count == 1)

        host.answersPings = false
        session.networkPathChanged(isUsable: true)
        try await Self.eventually { host.channels.count == 2 && session.state == .connected }
    }
}
