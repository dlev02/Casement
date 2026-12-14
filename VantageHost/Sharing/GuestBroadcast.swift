import CryptoKit
import Foundation
import Synchronization

/// A link has one source, one encrypted browser at a time and no access to HostSession.
/// Only the Mac can consent. Consent carries the id of the browser whose code was shown,
/// so a dialog still on screen after a reconnect cannot approve the new browser.
actor GuestBroadcast {
    nonisolated enum Update: Equatable, Sendable {
        case waiting
        case paused(Bool)
        case viewer(id: UUID, code: String, canPress: Bool, allowed: Bool)
        case ended
        case windowUnavailable
        case relayUnavailable
    }

    private enum Phase { case idle, registering, authenticating, waiting, joined, closing, ended }
    private typealias Message = URLSessionWebSocketTask.Message
    private static let outboxCapacity = 64
    private static let outboxBackpressureHigh = 12
    private static let outboxBackpressureLow = 8
    private static let maxModeSwitchesPerViewer = 4
    private static let minIDRInterval: Duration = .milliseconds(250)

    private let link: GuestLink
    private let session: any HostWindowSession
    private let selection: UUID
    private let deadline: ContinuousClock.Instant
    private let expires: Date
    private let update: @MainActor @Sendable (Update) -> Void
    private let client: URLSession
    private let socket: URLSessionWebSocketTask
    private let outbox = AsyncStream<Message>.makeStream(bufferingPolicy: .bufferingOldest(outboxCapacity))
    private let sendDepth = OutboxDepth()
    private var phase = Phase.idle
    private var lastResponse = ContinuousClock.now
    private var lastPing = ContinuousClock.now
    private var lastPress: ContinuousClock.Instant?
    private var lastIDRRequest: ContinuousClock.Instant?
    private var invitation: P256.KeyAgreement.PrivateKey?
    private var viewer: UUID?
    private var cipher: GuestCipher?
    private var consent: Consent?
    private var binding = UUID()
    private var target: WindowTarget?
    private var picture: GuestPicture?
    private var pictureID = UUID()
    private var paused = false
    private var viewerSupportsH264 = false
    private var modeSwitches = 0
    private var modeGeneration: UInt64 = 0
    private var sequence: UInt32 = 0
    private var lastAckedSequence: UInt32 = 0
    private var pictureStartSequence: UInt32 = 0
    // Accessibility rechecks this off the actor just before performing the press.
    // A changed picture invalidates the previous target even during a slow AX call.
    private nonisolated let displayed = Mutex<UInt32?>(nil)
    private var oldestUnackedAt: ContinuousClock.Instant?

    init(link: GuestLink, session: any HostWindowSession, selection: UUID, expires: Date,
         update: @escaping @MainActor @Sendable (Update) -> Void) {
        self.link = link
        self.session = session
        self.selection = selection
        self.expires = expires
        self.deadline = .now + .seconds(link.duration)
        self.update = update
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = TimeInterval(link.duration)
        config.timeoutIntervalForRequest = 25
        let client = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        self.client = client
        var request = URLRequest(url: link.endpoint)
        request.setValue("h264", forHTTPHeaderField: "X-Casement-Host-Caps")
        socket = client.webSocketTask(with: request)
        socket.maximumMessageSize = 512
    }

    private var live: Bool { phase != .ended && .now < deadline && Date() < expires }

    func run() async {
        guard phase == .idle else { return }
        phase = .registering
        await bind()
        guard live else { await stop(); return }
        socket.resume()
        let writer = Task { [weak self, outbox, socket, sendDepth] in
            do {
                for await message in outbox.stream {
                    try Task.checkCancellation()
                    try await socket.send(message)
                    if sendDepth.decrementedBelow(Self.outboxBackpressureLow) {
                        await self?.outboxDrained()
                    }
                }
            } catch { await self?.stop(.relayUnavailable) }
        }
        let timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                await self?.tick()
            }
        }
        defer { writer.cancel(); timer.cancel() }
        do {
            guard case .string(let challenge) = try await socket.receive(), live else { throw GuestLink.Failure.invalid }
            try queue(.string(link.registration(challenge: challenge)))
            guard case .string("ready") = try await socket.receive(), live else { throw GuestLink.Failure.invalid }
            try await listen()
            while live, !Task.isCancelled {
                let message = try await socket.receive()
                guard live else { break }
                switch message {
                case .string("join") where phase == .waiting:
                    phase = .authenticating
                    lastResponse = .now
                    let challenge = P256.KeyAgreement.PrivateKey()
                    invitation = challenge
                    try queue(.data(challenge.publicKey.x963Representation))
                case .string("left") where phase == .authenticating || phase == .joined || phase == .closing:
                    await forgetViewer()
                    if live { try await listen() }
                case .data(let data) where phase == .authenticating || phase == .joined:
                    do { try await receive(data) } catch { await reject() }
                case .data where phase == .closing: continue
                default: throw GuestLink.Failure.invalid
                }
            }
            await stop()
        } catch {
            await stop(live ? .relayUnavailable : .ended)
        }
    }

    private func listen() async throws {
        phase = .waiting
        try queue(.string("listen"))
        await update(.waiting)
    }

    private func outboxDrained() async {
        guard live, !paused, phase == .joined else { return }
        await picture?.networkDrained()
    }

    private func tick() async {
        guard live else { await stop(); return }
        let silence = ContinuousClock.now - lastResponse
        switch phase {
        case .registering where silence >= .seconds(15): await stop(.relayUnavailable)
        case .authenticating where silence >= .seconds(8): await reject()
        case .closing where silence >= .seconds(10): await stop(.relayUnavailable)
        case .joined:
            if silence >= .seconds(30) || oldestUnackedAt.map({ .now - $0 >= .seconds(20) }) == true {
                await reject()
            } else if .now - lastPing >= .seconds(10) {
                lastPing = .now
                do { try send(Data([4])) } catch { await stop(.relayUnavailable) }
            }
        default: break
        }
    }

    private func receive(_ data: Data) async throws {
        if let invitation {
            self.invitation = nil
            cipher = try link.admit(data, to: invitation)
            viewer = UUID()
            phase = .joined
            lastResponse = .now
            lastPing = .now
            try await reportAccess()
            await startPicture()
            return
        }
        guard let cipher, phase == .joined else { throw GuestLink.Failure.invalid }
        let message = try cipher.open(data)
        lastResponse = .now
        switch (message.first, message.count) {
        case (16, 5):
            let number = message.guestUInt32(at: 1)
            // Enforce strict monotonicity and upper bound against host-issued sequence numbers.
            guard number <= sequence, number >= lastAckedSequence else {
                throw GuestLink.Failure.invalid
            }
            guard number > lastAckedSequence else { return }
            lastAckedSequence = number
            if number == sequence {
                oldestUnackedAt = nil
                if number > pictureStartSequence {
                    displayed.withLock { $0 = number }
                }
            } else {
                oldestUnackedAt = .now
            }
            let inFlight = Int(sequence - max(pictureStartSequence, lastAckedSequence))
            await picture?.acknowledged(inFlight: inFlight)
        case (17, 1): break
        case (18, 2):
            let wantsH264 = (message[1] & 0x01) != 0
            guard wantsH264 != viewerSupportsH264, modeSwitches < Self.maxModeSwitchesPerViewer else { return }
            modeSwitches += 1
            modeGeneration &+= 1
            viewerSupportsH264 = wantsH264
            pictureStartSequence = sequence
            displayed.withLock { $0 = nil }
            oldestUnackedAt = nil
            await picture?.setMode(wantsH264 ? .h264 : .jpeg)
        case (19, 1):
            guard !paused, viewerSupportsH264,
                  lastIDRRequest.map({ .now - $0 >= Self.minIDRInterval }) ?? true else { return }
            lastIDRRequest = .now
            modeGeneration &+= 1
            pictureStartSequence = sequence
            displayed.withLock { $0 = nil }
            oldestUnackedAt = nil
            await picture?.requestKeyframe()
        case (32, 9):
            guard !paused, let consent, let press = target?.pressButton,
                  lastPress.map({ .now - $0 >= .milliseconds(180) }) ?? true else { return }
            lastPress = .now
            let number = message.guestUInt32(at: 1)
            guard lastAckedSequence == sequence, displayed.withLock({ $0 == number }) else {
                try send(Data([3]))
                return
            }
            let point = CGPoint(x: Double(message.guestUInt16(at: 5)) / 65535, y: Double(message.guestUInt16(at: 7)) / 65535)
            let accepted = await press(point, { consent.isCurrent && self.displayed.withLock { $0 == number } })
            if !accepted, live, self.consent === consent { try send(Data([3])) }
        default: throw GuestLink.Failure.invalid
        }
    }

    nonisolated func newConsent() -> Consent {
        Consent(deadline: deadline, expires: expires)
    }

    func allowClicks(_ approval: Consent?, for id: UUID) async {
        guard live, phase == .joined, viewer == id, !Task.isCancelled else { return }
        // A resize temporarily has no target. Revoking permission must still work then.
        consent?.revoke()
        consent = target?.pressButton != nil && approval?.isCurrent == true ? approval : nil
        do { try await reportAccess() } catch { await stop(.relayUnavailable) }
    }

    private func reportAccess() async throws {
        guard live, let viewer, let cipher else { return }
        let remaining = min(Double(link.duration), expires.timeIntervalSinceNow)
        guard remaining > 0 else { throw GuestLink.Failure.ended }
        try send(Data([2, consent == nil ? 0 : 1, paused ? 1 : 0]) + UInt32(remaining * 1_000).guestBytes)
        await update(.viewer(id: viewer, code: cipher.code, canPress: target?.pressButton != nil, allowed: consent != nil))
    }

    private func reject() async {
        guard live, phase == .authenticating || phase == .joined else { return }
        phase = .closing
        lastResponse = .now
        do { try queue(.string("kick")) } catch { await stop(.relayUnavailable); return }
        await forgetViewer()
        if live { await update(.waiting) }
    }

    private func forgetViewer() async {
        invitation = nil
        viewer = nil
        cipher = nil
        consent?.revoke()
        consent = nil
        lastPress = nil
        lastIDRRequest = nil
        viewerSupportsH264 = false
        modeSwitches = 0
        await stopPicture()
        sequence = 0
        lastAckedSequence = 0
        pictureStartSequence = 0
    }

    private func bind() async {
        let id = UUID()
        binding = id
        target = nil
        await stopPicture()
        guard live, binding == id else { return }
        do {
            let next = try await session.resolve(selection, resize: nil) { [weak self] change in
                Task { await self?.changed(change, binding: id) }
            }
            guard live, binding == id else { return }
            target = next
            if phase == .joined {
                if next.pressButton == nil { consent?.revoke(); consent = nil }
                try await reportAccess()
                await startPicture()
            }
        } catch { await stop(.windowUnavailable) }
    }

    private func changed(_ change: WindowChange, binding id: UUID) async {
        guard live, binding == id else { return }
        switch change {
        case .resized: await bind()
        case .paused(let value):
            guard paused != value else { return }
            paused = value
            if value { displayed.withLock { $0 = nil } }
            await update(.paused(value))
            guard live, paused == value, phase == .joined else { return }
            do { try await reportAccess() } catch { await stop(.relayUnavailable); return }
            if paused { await stopPicture() }
            else { await startPicture() }
        case .unavailable: await stop(.windowUnavailable)
        }
    }

    private func startPicture() async {
        guard live, !paused, let target, phase == .joined, picture == nil, let viewer else { return }
        let id = UUID()
        pictureID = id
        modeGeneration &+= 1
        pictureStartSequence = sequence
        let mode: GuestVideoMode = viewerSupportsH264 ? .h264 : .jpeg
        let captureFPS = mode == .h264 ? GuestPicture.h264FPS : GuestPicture.jpegFPS
        let depth = sendDepth
        let next = GuestPicture(source: target.makeCapture(captureFPS),
                                initialMode: mode,
                                isBackpressured: { depth.isAbove(Self.outboxBackpressureHigh) }) { [weak self] media in
            await self?.deliver(media, viewer: viewer, pictureID: id)
        }
        picture = next
        do { try await next.start() } catch {
            if self.picture === next { await stop(.windowUnavailable) }
        }
    }

    @concurrent private nonisolated static func checkVisible(_ check: @Sendable () -> Bool) async -> Bool {
        check()
    }

    private func deliver(_ media: GuestMedia, viewer: UUID, pictureID: UUID) async {
        guard live, !paused, self.viewer == viewer, self.pictureID == pictureID, let target else { return }
        if case .failed = media {
            await stop(.windowUnavailable)
            return
        }
        guard target.stillVisible() else { await stop(.windowUnavailable); return }
        let generation = modeGeneration
        if let liveVisible = target.liveVisible {
            let visible = await Self.checkVisible(liveVisible)
            guard live, !paused, self.viewer == viewer, self.pictureID == pictureID, self.modeGeneration == generation else { return }
            guard visible else { await stop(.windowUnavailable); return }
        }
        switch media {
        case .failed:
            await stop(.windowUnavailable)
        case .jpeg(let jpeg):
            guard sequence < .max else { await stop(.ended); return }
            sequence += 1
            displayed.withLock { $0 = nil }
            if oldestUnackedAt == nil { oldestUnackedAt = .now }
            do { try send(Data([1]) + sequence.guestBytes + jpeg) } catch { await stop(.relayUnavailable) }
        case .h264(let config, let keyframe, let timestampUs, let payload):
            guard sequence < .max else { await stop(.ended); return }
            if let config {
                do { try send(config) } catch { await stop(.relayUnavailable); return }
            }
            sequence += 1
            displayed.withLock { $0 = nil }
            if oldestUnackedAt == nil { oldestUnackedAt = .now }
            var packet = Data(capacity: 14 + payload.count)
            packet.append(6)
            packet.append(sequence.guestBytes)
            packet.append(keyframe ? 1 : 0)
            packet.append(timestampUs.guestBytes)
            packet.append(payload)
            do { try send(packet) } catch { await stop(.relayUnavailable) }
        }
    }

    private func stopPicture() async {
        let old = picture
        pictureID = UUID()
        modeGeneration &+= 1
        picture = nil
        pictureStartSequence = sequence
        displayed.withLock { $0 = nil }
        oldestUnackedAt = nil
        await old?.stop()
    }

    private func send(_ data: Data) throws {
        guard let cipher, live else { throw GuestLink.Failure.ended }
        try queue(.data(cipher.seal(data)))
    }

    private func queue(_ message: Message) throws {
        guard live, case .enqueued = outbox.continuation.yield(message) else { throw GuestLink.Failure.ended }
        sendDepth.increment()
    }

    func stop(_ reason: Update = .ended) async {
        guard phase != .ended else { return }
        phase = .ended
        consent?.revoke()
        outbox.continuation.finish()
        socket.cancel(with: .goingAway, reason: nil)
        client.invalidateAndCancel()
        target = nil
        await session.stop()
        await forgetViewer()
        await update(reason)
    }

    /// The owner can invalidate the same grant synchronously while the network actor
    /// awaits a response or the Accessibility query for a click is still running.
    nonisolated final class Consent: Sendable {
        private let granted = Mutex(true)
        private let deadline: ContinuousClock.Instant
        private let expires: Date

        fileprivate init(deadline: ContinuousClock.Instant, expires: Date) {
            self.deadline = deadline
            self.expires = expires
        }

        var isCurrent: Bool { granted.withLock { $0 } && .now < deadline && Date() < expires }
        func revoke() { granted.withLock { $0 = false } }
    }
}

private nonisolated final class OutboxDepth: Sendable {
    private let state = Mutex((count: 0, wasHigh: false))

    func increment() {
        state.withLock { $0.count += 1 }
    }

    func isAbove(_ high: Int) -> Bool {
        state.withLock {
            if $0.count >= high {
                $0.wasHigh = true
                return true
            }
            return false
        }
    }

    func decrementedBelow(_ low: Int) -> Bool {
        state.withLock {
            $0.count = max(0, $0.count - 1)
            if $0.wasHigh && $0.count < low {
                $0.wasHigh = false
                return true
            }
            return false
        }
    }
}

private nonisolated final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private nonisolated extension UInt64 {
    var guestBytes: Data { withUnsafeBytes(of: bigEndian) { Data($0) } }
}

private nonisolated extension Data {
    func guestUInt32(at offset: Int) -> UInt32 { withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).bigEndian } }
    func guestUInt16(at offset: Int) -> UInt16 { withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt16.self).bigEndian } }
}
