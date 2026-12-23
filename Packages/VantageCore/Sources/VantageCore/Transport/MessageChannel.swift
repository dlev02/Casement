import Foundation
import Network
import Synchronization
import os

public enum ChannelError: Error, Sendable {
    case notReady
    case closed
    case connectionFailed(String)
    case cancelled
}

/// A framed, bidirectional message stream over one `NWConnection`.
///
/// Outbound encoding, optional record sealing, and `NWConnection.send` run on a dedicated serial
/// send queue so callers' actors/threads never block on cryptography while strictly preserving
/// wire FIFO order and key transitions (`send(_:thenEncryptWith:)`).
///
/// Inbound reads run in a buffered loop on the connection's `.userInteractive` queue, parsing all
/// complete frames synchronously per TCP chunk and delivering into an O(1) ring buffer (or an
/// optional inline fast-path handler installed with `setFastPathHandler(_:)`).
///
/// After `encrypt(with:)` (or `send(_:thenEncryptWith:)`) every frame travels as a sealed record
/// (`SessionCrypto`). A sealed record that arrives before this side has its keys waits for them;
/// a plain frame that arrives after is a downgrade and ends the channel.
public actor MessageChannel {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let sendQueue: DispatchQueue
    private let log = Log(.channel)
    private var isStarted = false

    private let receiver: ReceivePump
    private let sendState = SendState()

    private static let ignoreSendError: @Sendable (NWError?) -> Void = { _ in }

    public var isClosed: Bool { receiver.inbound.withLock { $0.isClosed } }

    /// Bytes read from the network so far, whole frames or not: whether the peer is still there.
    public nonisolated var receivedByteCount: UInt64 { receiver.receivedBytes.load(ordering: .relaxed) }

    /// Whether frames in both directions are sealed records now.
    public var isEncrypted: Bool { receiver.inbound.withLock { $0.isEncrypted } }

    /// Returns true when a `.disconnect` frame from the peer is already decoded and waiting in
    /// the receive queue (without waiting for the network).
    public nonisolated func hasPendingDisconnect() -> Bool {
        receiver.inbound.withLock { $0.pending.containsDisconnect() }
    }

    public nonisolated var remoteEndpoint: NWEndpoint? { connection.currentPath?.remoteEndpoint }
    /// The address this side of the connection is bound to, once it has started (for an inbound
    /// connection on a host, which of its addresses the peer reached).
    public nonisolated var localEndpoint: NWEndpoint? { connection.currentPath?.localEndpoint }
    public nonisolated var endpoint: NWEndpoint { connection.endpoint }

    /// `frameLimit`: refuse frames with a larger payload (ending the channel) until
    /// `liftFrameLimit()`; nil allows up to `Frame.maxPayloadLength`.
    public init(connection: NWConnection, label: String = "vantage.channel", maxBufferedMessages: Int? = nil, frameLimit: UInt32? = nil) {
        self.connection = connection
        let receiveQueue = DispatchQueue(label: label, qos: .userInteractive)
        self.queue = receiveQueue
        self.sendQueue = DispatchQueue(label: "\(label).send", qos: .userInteractive)
        self.receiver = ReceivePump(connection: connection, queue: receiveQueue,
                                    maxBufferedMessages: maxBufferedMessages, frameLimit: frameLimit, log: log)
    }

    /// Installs (or clears when `nil`) a thread-safe inline fast-path handler invoked on the
    /// channel's serial receive queue (`vantage.channel`) for every message decoded after the
    /// handler is set.
    ///
    /// - Returning `true` consumes the message inline: it is neither enqueued into `pending` nor
    ///   delivered to `receive()` waiters, and it does not count toward `maxBufferedMessages`.
    /// - Returning `false` falls through to normal FIFO delivery via `pending` / `receive()`.
    /// - Ordering: every message decoded after installation is passed to `handler` synchronously
    ///   in strict wire FIFO order on the serial receive queue. Messages that were already
    ///   received and buffered in `pending` before `setFastPathHandler` was called remain in
    ///   `pending` and are delivered by `receive()` in FIFO order (they are not replayed through
    ///   `handler`). Callers should install the handler before streaming begins (or drain
    ///   `pending`) if earlier control messages establish state needed by fast-path messages.
    /// - The handler must be non-blocking and must not call `receive()`.
    public nonisolated func setFastPathHandler(_ handler: (@Sendable (Message) -> Bool)?) {
        receiver.fastPath.withLock { $0 = handler.map(FastPathHandler.init) }
    }

    /// A host allows full-size frames once the peer has signed in (or proved its file channel token).
    public func liftFrameLimit() {
        receiver.inbound.withLock { $0.frameLimit = nil }
    }

    /// Opens the connection and starts the receive loop. Resolves once the connection is ready.
    public func start() async throws {
        guard !isStarted else { return }
        isStarted = true
        let pump = receiver
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            let box = ResumeOnce(cont)
            connection.stateUpdateHandler = { [weak pump] state in
                switch state {
                case .ready:
                    box.resume(.success(()))
                    pump?.start()
                case .failed(let error):
                    box.resume(.failure(ChannelError.connectionFailed(error.localizedDescription)))
                    pump?.finish(error: error)
                case .cancelled:
                    box.resume(.failure(ChannelError.cancelled))
                    pump?.finish(error: nil)
                case .waiting(let error):
                    // Waiting means no viable path yet; surface as failure quickly so callers can retry.
                    box.resume(.failure(ChannelError.connectionFailed(error.localizedDescription)))
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    /// Returns the next message from the peer, or `nil` once the channel has closed cleanly.
    /// Single consumer: callers must not overlap `receive()` calls.
    public func receive() async throws -> Message? {
        let pump = receiver
        let (immediate, shouldResume): (Result<Message?, any Error>?, Bool) = pump.inbound.withLock { state in
            if let message = state.pending.popFirst() {
                let resume = state.shouldResumeBackpressure()
                return (.success(message), resume)
            }
            if let error = state.terminalError { return (.failure(error), false) }
            if state.isClosed { return (.success(nil), false) }
            return (nil, false)
        }
        if shouldResume {
            queue.async { pump.resumeFromBackpressure() }
        }
        if let immediate { return try immediate.get() }

        return try await withCheckedThrowingContinuation { cont in
            let (resolved, shouldResume): (Result<Message?, any Error>?, Bool) = pump.inbound.withLock { state in
                if let message = state.pending.popFirst() {
                    let resume = state.shouldResumeBackpressure()
                    return (.success(message), resume)
                }
                if let error = state.terminalError { return (.failure(error), false) }
                if state.isClosed { return (.success(nil), false) }
                precondition(state.waiter == nil, "MessageChannel.receive() called concurrently")
                state.waiter = cont
                if state.pausedAtEncryptionBoundary {
                    state.pausedAtEncryptionBoundary = false
                    return (nil, true)
                }
                return (nil, false)
            }
            if shouldResume {
                queue.async { pump.resumeFromBackpressure() }
            }
            if let resolved { cont.resume(with: resolved) }
        }
    }

    /// Sends a message and waits until the network stack has accepted it.
    public func send(_ message: Message) async throws {
        guard receiver.inbound.withLock({ $0.canSend }) else { throw ChannelError.closed }
        let frame = try message.encodedFrame()
        let connection = self.connection
        let sendState = self.sendState
        let pump = self.receiver
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            sendQueue.async {
                if !pump.inbound.withLock({ $0.canSend }) {
                    cont.resume(throwing: ChannelError.closed)
                    return
                }
                let content: Data
                if sendState.sealer != nil {
                    do { content = try sendState.sealer!.seal(frame) } catch { cont.resume(throwing: error); return }
                } else {
                    content = frame
                }
                connection.send(content: content, completion: .contentProcessed { error in
                    if let error {
                        cont.resume(throwing: ChannelError.connectionFailed(error.localizedDescription))
                    } else {
                        cont.resume()
                    }
                })
            }
        }
    }

    /// Seals everything from now on with `keys`, both ways. The client calls this once the
    /// host's challenge checks out, before it sends `authenticate`; the client side of a file
    /// channel right after `attachMedia`, and the host side once it has looked up the token.
    public func encrypt(with keys: SessionKeys) {
        installOpener(keys)
        let sendState = self.sendState
        sendQueue.async {
            sendState.sealer = RecordSealer(key: keys.sendKey)
        }
    }

    /// Sends `message` as it is, then seals everything after it: the host's `challenge`, which
    /// carries its key share. The receive side switches first, since the peer's next frame is
    /// already sealed; on the send queue the unsealed send and sealer install happen atomically
    /// in a single turn so no concurrent `sendDetached` can slip out unsealed after `message`.
    public func send(_ message: Message, thenEncryptWith keys: SessionKeys) async throws {
        guard receiver.inbound.withLock({ $0.canSend }) else { throw ChannelError.closed }
        installOpener(keys)
        let frame = try message.encodedFrame()
        let connection = self.connection
        let sendState = self.sendState
        let pump = self.receiver
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            sendQueue.async {
                if !pump.inbound.withLock({ $0.canSend }) {
                    cont.resume(throwing: ChannelError.closed)
                    return
                }
                let content: Data
                if sendState.sealer != nil {
                    do { content = try sendState.sealer!.seal(frame) } catch { cont.resume(throwing: error); return }
                } else {
                    content = frame
                }
                sendState.sealer = RecordSealer(key: keys.sendKey)
                connection.send(content: content, completion: .contentProcessed { error in
                    if let error {
                        cont.resume(throwing: ChannelError.connectionFailed(error.localizedDescription))
                    } else {
                        cont.resume()
                    }
                })
            }
        }
    }

    private func installOpener(_ keys: SessionKeys) {
        let pump = receiver
        enum Action { case none, wake, failPlaintext }
        let action: Action = pump.inbound.withLock { state in
            precondition(!state.isEncrypted, "MessageChannel is already encrypted")
            state.isEncrypted = true
            let wasPausedAtBoundary = state.pausedAtEncryptionBoundary
            state.pausedAtEncryptionBoundary = false
            state.installedOpener = RecordOpener(key: keys.receiveKey)
            if !state.pending.isEmpty {
                state.pending = MessageRingBuffer()
                return .failPlaintext
            }
            let wasWaitingForKeys = state.waitingForKeys
            state.waitingForKeys = false
            if (wasWaitingForKeys || wasPausedAtBoundary) && !state.isClosed {
                return .wake
            }
            return .none
        }
        switch action {
        case .none:
            break
        case .wake:
            queue.async { pump.onKeysAvailable() }
        case .failPlaintext:
            pump.finish(error: RecordError.plaintextAfterEncryption, dropPending: true)
        }
    }

    /// Tests only: a frame that skips the sealer, as something splicing into the stream would send.
    func sendUnsealedForTesting(_ message: Message) async throws {
        let frame = try message.encodedFrame()
        let connection = self.connection
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            sendQueue.async {
                connection.send(content: frame, completion: .contentProcessed { error in
                    if let error {
                        cont.resume(throwing: ChannelError.connectionFailed(error.localizedDescription))
                    } else {
                        cont.resume()
                    }
                })
            }
        }
    }

    /// Tests only: delivers a raw receive callback directly into the pump.
    func injectReceiveForTesting(content: Data?, isComplete: Bool, error: NWError?) {
        queue.async { [receiver] in
            receiver.handleReceiveForTesting(content: content, isComplete: isComplete, error: error)
        }
    }

    /// Hands a message to the connection now, in call order, and reports when the network stack
    /// has taken it (`.contentProcessed`) or failed. Lets a bulk sender keep a few messages in
    /// flight while still pacing to the link.
    public nonisolated func send(_ message: Message, completion: @escaping @Sendable ((any Error)?) -> Void) {
        let connection = self.connection
        let sendState = self.sendState
        let pump = self.receiver
        sendQueue.async {
            if !pump.inbound.withLock({ $0.canSend }) {
                completion(ChannelError.closed)
                return
            }
            let frame: Data
            do { frame = try message.encodedFrame() } catch { completion(error); return }
            let content: Data
            if sendState.sealer != nil {
                do { content = try sendState.sealer!.seal(frame) } catch { completion(error); return }
            } else {
                content = frame
            }
            connection.send(content: content, completion: .contentProcessed { error in
                completion(error.map { ChannelError.connectionFailed($0.localizedDescription) })
            })
        }
    }

    /// Fire-and-forget send for hot-path messages (video, cursor, input). Safe to call from any
    /// isolation; a send failure is surfaced by the receive loop ending, so it is ignored here.
    public nonisolated func sendDetached(_ message: Message) {
        let connection = self.connection
        let sendState = self.sendState
        let pump = self.receiver
        sendQueue.async {
            if !pump.inbound.withLock({ $0.canSend }) { return }
            guard let frame = try? message.encodedFrame() else { return }
            let content: Data
            if sendState.sealer != nil {
                guard let sealed = try? sendState.sealer!.seal(frame) else { return }
                content = sealed
            } else {
                content = frame
            }
            connection.send(content: content, completion: .contentProcessed(Self.ignoreSendError))
        }
    }

    /// Claims exclusive ownership of graceful shutdown synchronously, before any task
    /// cancellation runs. Once claimed, subsequent sends fail with `ChannelError.closed` and
    /// ordinary `close()` calls will not cancel the connection while the final frame flushes.
    @discardableResult
    public nonisolated func beginGracefulClose() -> Bool {
        receiver.inbound.withLock { state in
            guard !state.isClosed, !state.isGracefullyClosing else { return false }
            state.isGracefullyClosing = true
            return true
        }
    }

    /// Sends `message` (sealed if encrypted) through the serial send queue with
    /// `contentContext: .finalMessage` and `isComplete: true` so TCP sends a real FIN, waits for
    /// `.contentProcessed` and a brief peer close/drain bounded by `timeout`, then cancels the
    /// connection. Ordinary `close()` calls cannot preempt an in-progress graceful close.
    @discardableResult
    public func sendAndClose(_ message: Message, timeout: Duration = .milliseconds(250)) async -> Bool {
        let pump = receiver
        let claimed = pump.inbound.withLock { state -> Bool in
            guard !state.isClosed else { return false }
            if !state.isGracefullyClosing {
                state.isGracefullyClosing = true
            }
            return true
        }
        guard claimed else { return false }
        let alreadyClosing = pump.inbound.withLock { state -> Bool in
            guard !state.gracefulSendStarted else { return true }
            state.gracefulSendStarted = true
            return false
        }
        guard !alreadyClosing else { return false }

        let frame: Data
        do {
            frame = try message.encodedFrame()
        } catch {
            pump.finish(error: nil, force: true)
            return false
        }

        let deadline = ContinuousClock.now + timeout
        let connection = self.connection
        let sendState = self.sendState
        let sentOK = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let once = BoolResumeOnce(cont)
            let timer = Task.detached {
                do { try await Task.sleep(for: timeout) } catch { return }
                once.resume(false)
            }
            sendQueue.async {
                if pump.inbound.withLock({ $0.isClosed }) {
                    timer.cancel()
                    once.resume(false)
                    return
                }
                let content: Data
                if sendState.sealer != nil {
                    do {
                        content = try sendState.sealer!.seal(frame)
                    } catch {
                        timer.cancel()
                        once.resume(false)
                        return
                    }
                } else {
                    content = frame
                }
                connection.send(content: content, contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { error in
                    timer.cancel()
                    once.resume(error == nil)
                })
            }
        }

        if sentOK {
            let remaining = deadline - ContinuousClock.now
            if remaining > .zero {
                await pump.waitForClose(timeout: remaining)
            }
        }
        pump.finish(error: nil, force: true)
        return sentOK
    }

    public func close() {
        receiver.finish(error: nil, force: false)
    }

    /// Cancels the connection from any isolation, now, for a caller that may not get to await
    /// `close` (an app about to be suspended). The receive loop then ends as it would on a drop.
    public nonisolated func cancelNow() {
        connection.cancel()
    }
}

/// Outbound sealer state confined exclusively to `MessageChannel.sendQueue`.
private final class SendState: @unchecked Sendable {
    var sealer: RecordSealer?
}

/// Keep the fast-path closure inside a concrete value. Passing a bare optional closure through
/// `Mutex.withLock`'s `inout` parameter accumulates Swift reabstraction thunks on every read.
private struct FastPathHandler: Sendable {
    let handle: @Sendable (Message) -> Bool
}

/// Shared synchronization state between the receive queue (`ReceivePump`) and actor callers.
private struct InboundState: ~Copyable {
    var pending = MessageRingBuffer()
    var waiter: CheckedContinuation<Message?, any Error>?
    var terminalError: (any Error)?
    var isClosed = false
    var isGracefullyClosing = false
    var gracefulSendStarted = false
    var gracefulCloseWaiter: (@Sendable () -> Void)?
    let maxBufferedMessages: Int?
    var pausedForBackpressure = false
    var pausedAtEncryptionBoundary = false
    var isEncrypted = false
    var installedOpener: RecordOpener?
    var waitingForKeys = false
    var frameLimit: UInt32?

    var canSend: Bool { !isClosed && !isGracefullyClosing }

    init(maxBufferedMessages: Int?, frameLimit: UInt32?) {
        self.maxBufferedMessages = maxBufferedMessages
        self.frameLimit = frameLimit
    }

    mutating func shouldResumeBackpressure() -> Bool {
        guard pausedForBackpressure, !isClosed, pending.count < (maxBufferedMessages ?? .max) else {
            return false
        }
        pausedForBackpressure = false
        return true
    }
}

/// O(1) circular FIFO buffer for decoded inbound messages. Clears popped slots immediately so
/// large video frames and file chunks are never retained after consumption.
struct MessageRingBuffer: Sendable {
    private var storage: [Message?] = []
    private var head: Int = 0
    private(set) var count: Int = 0

    var isEmpty: Bool { count == 0 }

    mutating func append(_ message: Message) {
        if count == storage.count {
            grow()
        }
        let tail = (head + count) & (storage.count - 1)
        storage[tail] = message
        count += 1
    }

    mutating func popFirst() -> Message? {
        guard count > 0 else { return nil }
        let message = storage[head]!
        storage[head] = nil
        head = (head + 1) & (storage.count - 1)
        count -= 1
        if count == 0 {
            head = 0
        }
        return message
    }

    func containsDisconnect() -> Bool {
        guard count > 0, !storage.isEmpty else { return false }
        let mask = storage.count - 1
        for offset in 0 ..< count {
            if case .disconnect = storage[(head + offset) & mask] {
                return true
            }
        }
        return false
    }

    private mutating func grow() {
        let newCapacity = max(16, storage.count * 2)
        var newStorage = [Message?](repeating: nil, count: newCapacity)
        if count > 0 {
            let firstPart = min(count, storage.count - head)
            for index in 0 ..< firstPart {
                newStorage[index] = storage[head + index]
            }
            let remaining = count - firstPart
            for index in 0 ..< remaining {
                newStorage[firstPart + index] = storage[index]
            }
        }
        storage = newStorage
        head = 0
    }
}

/// Runs the buffered TCP receive + frame parse loop directly on `queue` (`vantage.channel`,
/// `.userInteractive`), avoiding per-frame actor hops and continuation storms.
///
/// Mutable parser properties (`buffer`, `readOffset`, `opener`, `limitLifted`, `receiveInFlight`,
/// `sawEOF`) are touched exclusively on `queue`.
private final class ReceivePump: @unchecked Sendable {
    /// Upper bound per `NWConnection.receive` call. `minimumIncompleteLength` stays at `1` so
    /// macOS content filters (`ne_filter`) never drop chunks.
    private static let maxReceiveChunk = 262_144
    /// Cap pre-allocation hints on partially received frames.
    private static let maxReserveHint = 4 * 1024 * 1024
    /// Compact the sliding receive buffer once at least this much prefix has been consumed.
    private static let compactThreshold = 65_536

    private let connection: NWConnection
    private let queue: DispatchQueue
    let inbound: Mutex<InboundState>
    let fastPath = Mutex<FastPathHandler?>(nil)
    let receivedBytes = Atomic<UInt64>(0)
    private let log: Log

    // Queue-confined state.
    private var buffer = Data()
    private var readOffset = 0
    private var opener: RecordOpener?
    private var limitLifted = false
    private var receiveInFlight = false
    private var sawEOF = false
    private var deferredError: (any Error)?

    init(connection: NWConnection, queue: DispatchQueue, maxBufferedMessages: Int?, frameLimit: UInt32?, log: Log) {
        self.connection = connection
        self.queue = queue
        self.inbound = Mutex(InboundState(maxBufferedMessages: maxBufferedMessages, frameLimit: frameLimit))
        self.log = log
    }

    private var unreadCount: Int { buffer.count - readOffset }

    /// Called on `queue` when the connection becomes `.ready`.
    func start() {
        scheduleReceiveIfNeeded()
    }

    /// Called on `queue` when `receive()` drains `pending` below `maxBufferedMessages`.
    func resumeFromBackpressure() {
        drainBufferAndContinue()
    }

    /// Called on `queue` after `encrypt(with:)` or `send(_:thenEncryptWith:)` installs keys while
    /// a sealed record was waiting in `buffer`.
    func onKeysAvailable() {
        drainBufferAndContinue()
    }

    /// Safe to call from any thread/actor.
    /// When `force` is false (ordinary `close()`), an in-progress graceful close keeps ownership
    /// until `sendAndClose` finishes flushing or times out.
    func finish(error: (any Error)?, dropPending: Bool = false, force: Bool = true) {
        let (didClose, waiter, closeWaiter): (Bool, CheckedContinuation<Message?, any Error>?, (@Sendable () -> Void)?) = inbound.withLock { state in
            guard !state.isClosed else { return (false, nil, nil) }
            if !force && state.isGracefullyClosing { return (false, nil, nil) }
            state.isClosed = true
            state.terminalError = error
            if dropPending { state.pending = MessageRingBuffer() }
            state.pausedForBackpressure = false
            state.pausedAtEncryptionBoundary = false
            state.waitingForKeys = false
            let waiter = state.waiter
            state.waiter = nil
            let closeWaiter = state.gracefulCloseWaiter
            state.gracefulCloseWaiter = nil
            return (true, waiter, closeWaiter)
        }
        guard didClose else { return }
        if let waiter {
            if let error { waiter.resume(throwing: error) } else { waiter.resume(returning: nil) }
        }
        closeWaiter?()
        connection.cancel()
        queue.async { [weak self] in
            self?.buffer = Data()
            self?.readOffset = 0
            self?.deferredError = nil
            self?.sawEOF = false
        }
    }

    func waitForClose(timeout: Duration) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let once = VoidResumeOnce(cont)
            let timer = Mutex<Task<Void, Never>?>(nil)
            let alreadyClosed = inbound.withLock { state -> Bool in
                if state.isClosed { return true }
                state.gracefulCloseWaiter = {
                    timer.withLock { $0?.cancel() }
                    once.resume()
                }
                return false
            }
            if alreadyClosed {
                once.resume()
                return
            }
            let sleepTask = Task.detached { [weak self] in
                do { try await Task.sleep(for: timeout) } catch { return }
                self?.inbound.withLock { $0.gracefulCloseWaiter = nil }
                once.resume()
            }
            timer.withLock { $0 = sleepTask }
            // In case `finish` ran right between releasing `inbound` and storing `sleepTask`.
            if inbound.withLock({ $0.isClosed }) {
                sleepTask.cancel()
                once.resume()
            }
        }
    }

    private func scheduleReceiveIfNeeded() {
        guard !receiveInFlight else { return }
        let shouldStop = inbound.withLock { $0.isClosed || $0.pausedForBackpressure || $0.waitingForKeys || $0.pausedAtEncryptionBoundary }
        guard !shouldStop else { return }
        if let error = deferredError {
            deferredError = nil
            finish(error: error, force: true)
            return
        }
        if sawEOF {
            finish(error: nil, force: true)
            return
        }
        receiveInFlight = true
        // Never ask `NWConnection` for a large `minimumIncompleteLength`: on a Mac with a content
        // filter (Little Snitch, macOS 27), non-loopback connections run through `ne_filter`,
        // which silently dropped chunks whenever a receive waited for 16 KB or more.
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.maxReceiveChunk) { [weak self] content, _, isComplete, error in
            guard let self else { return }
            self.receiveInFlight = false
            self.handleReceive(content: content, isComplete: isComplete, error: error)
        }
    }

    func handleReceiveForTesting(content: Data?, isComplete: Bool, error: NWError?) {
        handleReceive(content: content, isComplete: isComplete, error: error)
    }

    private func handleReceive(content: Data?, isComplete: Bool, error: NWError?) {
        if let content { receivedBytes.wrappingAdd(UInt64(content.count), ordering: .relaxed) }
        if let error {
            let channelError = ChannelError.connectionFailed(error.localizedDescription)
            if !inbound.withLock({ $0.isClosed }) {
                log.debug("receive loop ended: \(channelError.localizedDescription)")
            }
            if let content, !content.isEmpty {
                appendToBuffer(content)
                deferredError = channelError
                if isComplete { sawEOF = true }
                drainBufferAndContinue()
                return
            }
            finish(error: channelError, force: true)
            return
        }
        if let content, !content.isEmpty {
            appendToBuffer(content)
            if isComplete {
                sawEOF = true
            }
            drainBufferAndContinue()
        } else {
            finish(error: nil, force: true)
        }
    }

    private func appendToBuffer(_ chunk: Data) {
        if unreadCount == 0 {
            buffer = chunk
            readOffset = 0
            return
        }
        if readOffset > 0 && (readOffset >= Self.compactThreshold || readOffset >= unreadCount) {
            let unread = unreadCount
            var next = Data(capacity: unread + chunk.count)
            next.append(buffer[(buffer.startIndex + readOffset)...])
            next.append(chunk)
            buffer = next
            readOffset = 0
        } else {
            buffer.append(chunk)
        }
    }

    private func advanceBuffer(by count: Int) {
        readOffset += count
        if readOffset >= buffer.count {
            buffer = Data()
            readOffset = 0
        }
    }

    private func currentFrameLimit() -> UInt32? {
        if limitLifted { return nil }
        let limit = inbound.withLock { $0.frameLimit }
        if limit == nil { limitLifted = true }
        return limit
    }

    private func drainBufferAndContinue() {
        do {
            while true {
                let pausedOrClosed = inbound.withLock { $0.isClosed || $0.pausedForBackpressure || $0.waitingForKeys || $0.pausedAtEncryptionBoundary }
                if pausedOrClosed { return }

                guard unreadCount >= Frame.headerLength else { break }

                let headerStart = buffer.startIndex + readOffset
                let firstByte = buffer[headerStart]
                let message: Message
                let isEncryptionBoundary: Bool
                let isSealed: Bool

                if firstByte == SessionCrypto.recordMagic {
                    let headerSlice = buffer[headerStart ..< headerStart + Frame.headerLength]
                    let sealedLength = try RecordOpener.sealedLength(ofHeader: headerSlice)
                    if let limit = currentFrameLimit(),
                       sealedLength > Int(limit) + Frame.headerLength + SessionCrypto.tagLength {
                        throw FrameError.payloadTooLarge(UInt32(sealedLength))
                    }
                    let totalLength = Frame.headerLength + sealedLength
                    guard unreadCount >= totalLength else {
                        reserveIfAligned(totalLength)
                        break
                    }

                    if opener == nil {
                        let installed: RecordOpener? = inbound.withLock { state in
                            if let ready = state.installedOpener {
                                state.installedOpener = nil
                                return ready
                            }
                            if !state.isClosed {
                                // The peer switched first (the host's challenge, a file channel's
                                // attach): hold the record in `buffer` until this side installs
                                // keys or closes.
                                state.waitingForKeys = true
                            }
                            return nil
                        }
                        guard let installed else { return }
                        opener = installed
                    }

                    let sealedStart = headerStart + Frame.headerLength
                    let sealedSlice = buffer[sealedStart ..< headerStart + totalLength]
                    let frame = try opener!.open(header: headerSlice, sealed: sealedSlice)
                    advanceBuffer(by: totalLength)
                    message = try Self.decodeFrame(frame)
                    isEncryptionBoundary = false
                    isSealed = true
                } else {
                    if opener == nil {
                        let installed: RecordOpener? = inbound.withLock { state in
                            guard let ready = state.installedOpener else { return nil }
                            state.installedOpener = nil
                            return ready
                        }
                        if let installed { opener = installed }
                    }
                    guard opener == nil else { throw RecordError.plaintextAfterEncryption }

                    let headerSlice = buffer[headerStart ..< headerStart + Frame.headerLength]
                    let header = try Frame.Header.decode(headerSlice)
                    if let limit = currentFrameLimit(), header.length > limit {
                        throw FrameError.payloadTooLarge(header.length)
                    }
                    let payloadLength = Int(header.length)
                    let totalLength = Frame.headerLength + payloadLength
                    guard unreadCount >= totalLength else {
                        reserveIfAligned(totalLength)
                        break
                    }

                    let payload: Data
                    if payloadLength == 0 {
                        payload = Data()
                    } else {
                        let payloadStart = headerStart + Frame.headerLength
                        let payloadEnd = headerStart + totalLength
                        if !Self.retainsPayloadSlice(header.kind)
                            || buffer.count <= payloadLength * 2
                            || buffer.count - payloadLength <= 4_096 {
                            payload = buffer[payloadStart ..< payloadEnd]
                        } else {
                            // Avoid pinning a large multi-frame receive buffer for a tiny retained
                            // packet (e.g. a 60-byte audio packet beside a 256 KiB frame).
                            payload = Data(buffer[payloadStart ..< payloadEnd])
                        }
                    }
                    advanceBuffer(by: totalLength)
                    message = try Message.decode(kind: header.kind, payload: payload)
                    switch message {
                    case .challenge, .attachMedia:
                        isEncryptionBoundary = true
                    default:
                        isEncryptionBoundary = false
                    }
                    isSealed = false
                }

                if !isSealed && inbound.withLock({ $0.isEncrypted }) {
                    throw RecordError.plaintextAfterEncryption
                }
                if !isEncryptionBoundary, let fast = fastPath.withLock({ $0 }), fast.handle(message) {
                    continue
                }
                if !deliver(message, sealed: isSealed, pauseAtBoundary: isEncryptionBoundary) {
                    return
                }
            }
        } catch {
            if !inbound.withLock({ $0.isClosed }) {
                log.debug("receive loop ended: \(error.localizedDescription)")
            }
            finish(error: (error as? ChannelError) == .closed ? nil : error)
            return
        }

        scheduleReceiveIfNeeded()
    }

    private func reserveIfAligned(_ totalLength: Int) {
        if readOffset == 0 && buffer.count < totalLength {
            buffer.reserveCapacity(min(totalLength, Self.maxReserveHint))
        }
    }

    @discardableResult
    private func deliver(_ message: Message, sealed: Bool, pauseAtBoundary: Bool) -> Bool {
        enum Delivery {
            case failPlaintext
            case resume(CheckedContinuation<Message?, any Error>)
            case queued
        }
        let result: Delivery = inbound.withLock { state in
            guard !state.isClosed else { return .queued }
            if !sealed && state.isEncrypted {
                state.pending = MessageRingBuffer()
                return .failPlaintext
            }
            if pauseAtBoundary && !state.isEncrypted {
                state.pausedAtEncryptionBoundary = true
            }
            if let waiter = state.waiter {
                state.waiter = nil
                return .resume(waiter)
            }
            state.pending.append(message)
            if let max = state.maxBufferedMessages, state.pending.count >= max {
                state.pausedForBackpressure = true
            }
            return .queued
        }
        switch result {
        case .failPlaintext:
            finish(error: RecordError.plaintextAfterEncryption, dropPending: true)
            return false
        case .resume(let waiter):
            waiter.resume(returning: message)
            return true
        case .queued:
            return true
        }
    }

    /// One whole frame opened from a record: its header must account for every byte.
    private static func decodeFrame(_ frame: Data) throws -> Message {
        let header = try Frame.Header.decode(frame.prefix(Frame.headerLength))
        guard Int(header.length) == frame.count - Frame.headerLength else { throw RecordError.malformed }
        return try Message.decode(kind: header.kind, payload: frame.dropFirst(Frame.headerLength))
    }

    private static func retainsPayloadSlice(_ kind: MessageKind) -> Bool {
        switch kind {
        case .videoFrame, .stillFrame, .audioPacket, .micAudio, .fileChunkToClient, .fileChunkToHost:
            true
        default:
            false
        }
    }
}

extension ChannelError: Equatable {
    public static func == (lhs: ChannelError, rhs: ChannelError) -> Bool {
        switch (lhs, rhs) {
        case (.notReady, .notReady), (.closed, .closed), (.cancelled, .cancelled): true
        case (.connectionFailed(let a), .connectionFailed(let b)): a == b
        default: false
        }
    }
}

/// Guards a continuation so racing state callbacks resume it at most once.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, any Error>?

    init(_ continuation: CheckedContinuation<Void, any Error>) {
        self.continuation = continuation
    }

    func resume(_ result: Result<Void, any Error>) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(with: result)
    }
}

private final class BoolResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: Bool) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: value)
    }
}

private final class VoidResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?

    init(_ continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    func resume() {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume()
    }
}
