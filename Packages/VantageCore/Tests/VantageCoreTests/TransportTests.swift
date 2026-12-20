import CryptoKit
import Foundation
import Network
import Synchronization
import Testing
@testable import VantageCore

/// Round-trips messages over a real loopback TCP connection to validate framing + the channel.
@Test func channelRoundTripsOverLoopback() async throws {
    let port = NWEndpoint.Port(rawValue: UInt16.random(in: 34_000 ... 44_000))!
    let parameters = VantageNetwork.tcpParameters()
    let listener = try NWListener(using: parameters, on: port)

    // Accept one connection and echo the first two messages back.
    let acceptedChannel = AsyncStream<MessageChannel> { continuation in
        listener.newConnectionHandler = { connection in
            let channel = MessageChannel(connection: connection, label: "test.server")
            continuation.yield(channel)
            continuation.finish()
        }
    }
    listener.start(queue: .global())
    defer { listener.cancel() }

    let clientConnection = NWConnection(host: .ipv4(.loopback), port: port, using: parameters)
    let client = MessageChannel(connection: clientConnection, label: "test.client")
    try await client.start()

    var serverIterator = acceptedChannel.makeAsyncIterator()
    guard let server = await serverIterator.next() else { Issue.record("no server channel"); return }
    try await server.start()

    // Client → server: a JSON control message and a binary hot-path message.
    let hello = Hello(clientName: "iPad", deviceModel: "iPad16,3", appVersion: "1.0", clientPublicKey: Data(repeating: 1, count: 32), supportedCodecs: [.hevc], maxDecodeWidth: 4096, maxDecodeHeight: 2304, viewport: Viewport(widthPoints: 1210, heightPoints: 834, scale: 2))
    try await client.send(.hello(hello))
    let pointer = PointerEvent(action: .down, button: .left, x: 100, y: 200, clickCount: 1)
    client.sendDetached(.pointerEvent(pointer))

    var received: [Message] = []
    while received.count < 2, let message = try await server.receive() {
        received.append(message)
    }
    #expect(received.count == 2)
    guard case .hello(let backHello) = received[0] else { Issue.record("expected hello"); return }
    #expect(backHello.clientName == "iPad")
    guard case .pointerEvent(let backPointer) = received[1] else { Issue.record("expected pointer"); return }
    #expect(backPointer == pointer)

    await client.close()
    await server.close()
}

private func loopbackChannelPair() async throws -> (client: MessageChannel, server: MessageChannel, listener: NWListener) {
    let listener = try NWListener(using: VantageNetwork.tcpParameters(), on: .any)
    let accepted = AsyncStream<MessageChannel> { continuation in
        listener.newConnectionHandler = { connection in
            continuation.yield(MessageChannel(connection: connection, label: "test.server"))
            continuation.finish()
        }
    }
    let ready = AsyncStream<NWEndpoint.Port> { continuation in
        listener.stateUpdateHandler = { state in
            if case .ready = state, let port = listener.port {
                continuation.yield(port)
                continuation.finish()
            }
        }
    }
    listener.start(queue: .global())
    var readyIterator = ready.makeAsyncIterator()
    let port = try #require(await readyIterator.next())
    let client = MessageChannel(connection: NWConnection(host: .ipv4(.loopback), port: port, using: VantageNetwork.tcpParameters()),
                                label: "test.client")
    try await client.start()
    var serverIterator = accepted.makeAsyncIterator()
    let server = try #require(await serverIterator.next())
    try await server.start()
    return (client, server, listener)
}

@Test func fastPathHandlerInterceptsInlineAndPreservesFIFO() async throws {
    let (client, server, listener) = try await loopbackChannelPair()
    defer { listener.cancel() }

    let intercepted = Mutex<[Float]>([])
    server.setFastPathHandler { message in
        if case .pointerEvent(let event) = message {
            intercepted.withLock { $0.append(event.x) }
            return true
        }
        return false
    }

    let count = 100
    for index in 0 ..< count {
        client.sendDetached(.pointerEvent(PointerEvent(action: .move, x: Float(index), y: 0)))
        client.sendDetached(.ping(Ping(sentAtNanos: UInt64(index))))
    }

    var pings: [UInt64] = []
    while pings.count < count, let message = try await server.receive() {
        guard case .ping(let ping) = message else {
            Issue.record("expected only non-intercepted ping, got \(message.kind)")
            return
        }
        pings.append(ping.sentAtNanos)
    }
    #expect(pings == (0 ..< UInt64(count)).map { $0 })
    #expect(intercepted.withLock { $0 } == (0 ..< count).map { Float($0) })

    // Clearing the handler returns subsequent pointer events to normal `receive()` delivery.
    server.setFastPathHandler(nil)
    let trailing = PointerEvent(action: .up, x: 999, y: 1)
    try await client.send(.pointerEvent(trailing))
    guard case .pointerEvent(let back)? = try await server.receive() else {
        Issue.record("expected pointer event after clearing fast-path handler")
        return
    }
    #expect(back == trailing)

    await client.close()
    await server.close()
}

@Test func sendThenEncryptIsAtomicWithTrailingDetachedSends() async throws {
    let (client, host, listener) = try await loopbackChannelPair()
    defer { listener.cancel() }

    let c2h = SymmetricKey(size: .bits256)
    let h2c = SymmetricKey(size: .bits256)
    let fileSecret = SymmetricKey(size: .bits256)
    let hostKeys = SessionKeys(role: .host, clientToHost: c2h, hostToClient: h2c, fileSecret: fileSecret)
    let clientKeys = SessionKeys(role: .client, clientToHost: c2h, hostToClient: h2c, fileSecret: fileSecret)

    let challenge = Challenge(hostName: "Mac", hostVersion: "1.0", hostPublicKey: Data(repeating: 1, count: 32),
                              nonce: Data(repeating: 2, count: 32), isPaired: true)
    try await host.send(.challenge(challenge), thenEncryptWith: hostKeys)
    for index in 1 ... 30 {
        host.sendDetached(.ping(Ping(sentAtNanos: UInt64(index))))
    }

    guard case .challenge(let receivedChallenge)? = try await client.receive() else {
        Issue.record("expected plain challenge")
        return
    }
    #expect(receivedChallenge.hostName == "Mac")
    await client.encrypt(with: clientKeys)

    var received: [UInt64] = []
    while received.count < 30, let message = try await client.receive() {
        guard case .ping(let ping) = message else { Issue.record("unexpected \(message.kind)"); return }
        received.append(ping.sentAtNanos)
    }
    #expect(received == Array(1 ... 30))

    await client.close()
    await host.close()
}

@Test func messageRingBufferPreservesFIFOAcrossWraparoundAndGrowth() {
    var ring = MessageRingBuffer()
    for index in 0 ..< 12 {
        ring.append(.ping(Ping(sentAtNanos: UInt64(index))))
    }
    for expected in 0 ..< 8 {
        guard case .ping(let ping)? = ring.popFirst() else { Issue.record("missing item \(expected)"); return }
        #expect(ping.sentAtNanos == UInt64(expected))
    }
    // Wrap tail past end of initial 16-slot buffer and force growth.
    for index in 12 ..< 40 {
        ring.append(.ping(Ping(sentAtNanos: UInt64(index))))
    }
    #expect(ring.count == 32)
    var drained: [UInt64] = []
    while let message = ring.popFirst() {
        guard case .ping(let ping) = message else { Issue.record("unexpected kind"); return }
        drained.append(ping.sentAtNanos)
    }
    #expect(drained == Array(8 ..< 40))
    #expect(ring.isEmpty)
}

@Test func sendAndCloseDeliversDisconnectWithFINAndIgnoresPreemptingClose() async throws {
    let (client, server, listener) = try await loopbackChannelPair()
    defer { listener.cancel() }

    // Calling close() after beginGracefulClose() must not preempt the pending graceful send.
    #expect(client.beginGracefulClose())
    await client.close()
    #expect(!(await client.isClosed))

    let flushed = await client.sendAndClose(.disconnect(DisconnectMessage(reason: "closed")), timeout: .milliseconds(500))
    #expect(flushed)

    // Subsequent sends are rejected once graceful shutdown began.
    do {
        try await client.send(.ping(Ping(sentAtNanos: 1)))
        Issue.record("expected send after sendAndClose to fail")
    } catch {
        #expect(error as? ChannelError == .closed)
    }

    guard case .disconnect(let goodbye)? = try await server.receive() else {
        Issue.record("expected disconnect frame before EOF")
        return
    }
    #expect(goodbye.reason == "closed")
    let eof = try await server.receive()
    #expect(eof == nil)
    await server.close()
}

@Test func sendAndCloseSealsDisconnectWhenEncrypted() async throws {
    let (client, server, listener) = try await loopbackChannelPair()
    defer { listener.cancel() }

    let c2h = SymmetricKey(size: .bits256)
    let h2c = SymmetricKey(size: .bits256)
    let fileSecret = SymmetricKey(size: .bits256)
    let clientKeys = SessionKeys(role: .client, clientToHost: c2h, hostToClient: h2c, fileSecret: fileSecret)
    let serverKeys = SessionKeys(role: .host, clientToHost: c2h, hostToClient: h2c, fileSecret: fileSecret)
    await client.encrypt(with: clientKeys)
    await server.encrypt(with: serverKeys)

    let flushed = await client.sendAndClose(.disconnect(DisconnectMessage(reason: "encrypted-close")), timeout: .milliseconds(500))
    #expect(flushed)

    guard case .disconnect(let goodbye)? = try await server.receive() else {
        Issue.record("expected sealed disconnect frame before EOF")
        return
    }
    #expect(goodbye.reason == "encrypted-close")
    let eof = try await server.receive()
    #expect(eof == nil)
    await server.close()
}

@Test func receiveWithErrorStillDrainsBufferedDisconnectBeforeError() async throws {
    let connection = NWConnection(host: .ipv4(.loopback), port: 9, using: VantageNetwork.tcpParameters())
    let channel = MessageChannel(connection: connection, label: "test.deferred-error", maxBufferedMessages: 1)

    let pingFrame = try Message.ping(Ping(sentAtNanos: 42)).encodedFrame()
    let disconnectFrame = try Message.disconnect(DisconnectMessage(reason: "closed")).encodedFrame()
    var combined = Data()
    combined.append(pingFrame)
    combined.append(disconnectFrame)

    // Backpressure pauses draining after the first frame; the deferred error must stay queued
    // until both the first frame and the second `.disconnect` frame have been consumed.
    await channel.injectReceiveForTesting(content: combined, isComplete: false, error: .posix(.ECONNRESET))

    guard case .ping(let ping)? = try await channel.receive() else {
        Issue.record("expected ping before disconnect")
        return
    }
    #expect(ping.sentAtNanos == 42)
    let stillOpen = !(await channel.isClosed)
    #expect(channel.hasPendingDisconnect() || stillOpen)

    guard case .disconnect(let goodbye)? = try await channel.receive() else {
        Issue.record("expected disconnect frame to survive accompanying receive error")
        return
    }
    #expect(goodbye.reason == "closed")

    do {
        _ = try await channel.receive()
        Issue.record("expected deferred connectionFailed error after draining frames")
    } catch let error as ChannelError {
        if case .connectionFailed = error {
            // expected
        } else {
            Issue.record("expected connectionFailed, got \(error)")
        }
    }
}
