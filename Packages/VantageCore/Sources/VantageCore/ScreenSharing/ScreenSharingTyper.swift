import CommonCrypto
import CryptoKit
import Foundation
import Network

/// Types text through macOS's own Screen Sharing server (screensharingd, RFB on port 5900).
///
/// Third-party apps can't post keystrokes into secure fields or the lock screen (Secure Event
/// Input), but screensharingd is part of the OS and can — that's how Screens types a Mac password.
/// This client does the bare minimum: RFB 3.889 handshake, Apple Remote Desktop authentication
/// (security type 30, Diffie-Hellman → MD5 → AES-128-ECB credentials), ClientInit, KeyEvents,
/// then disconnects or stays idle after a lock-screen Return. It never requests framebuffer
/// updates. Screen Sharing (or Remote Management) must be on for the supplied Mac account.
public enum ScreenSharingTyper {
    public static let defaultPort: UInt16 = 5900

    public enum TypeError: Error, Sendable, Equatable {
        case unreachable(String)
        case notScreenSharing
        case unsupportedAuthentication([UInt8])
        case authenticationFailed(String)
        case protocolError(String)
        case timedOut
    }

    /// Only the transport survives submission. Its owner can drop it but cannot send more keys.
    public final class IdleConnection: Sendable {
        private let connection: RFBConnection
        fileprivate init(_ connection: RFBConnection) { self.connection = connection }
        deinit { connection.close() }
    }

    /// Connects, authenticates, types `text` (plus Return if asked), and disconnects unless
    /// the foreground session takes ownership of a submitted lock-screen connection.
    ///
    /// `wakeLockScreen` is for the lock screen and the login window: a Shift tap first wakes the
    /// password field (the first key at a sleeping lock screen only brings the field up), then
    /// ⌘A and Backspace clear whatever an earlier try left in it. Never for a password field or
    /// dialog in the session, where a stray key could reach the wrong place.
    public static func type(_ text: String, pressReturn: Bool, host: String, port: UInt16 = defaultPort,
                            username: String, password: String, wakeLockScreen: Bool = false,
                            timeout: Duration = .seconds(12),
                            onLockScreenReturn: (@Sendable (IdleConnection) async -> Void)? = nil,
                            stillValid: @escaping @Sendable () async -> Bool = { true }) async throws {
        let steps = plan(for: text, pressReturn: pressReturn, wakeLockScreen: wakeLockScreen)
        let session = RFBConnection(host: host, port: port)
        var transferred = false
        defer { if !transferred { session.close() } }
        // Closing the socket fails any read still waiting on it.
        let finished = OnceFlag()
        let watchdog = Task {
            try await Task.sleep(for: timeout)
            if finished.claim() { session.close() }
        }
        defer { watchdog.cancel() }
        let clock = ContinuousClock()
        let started = clock.now
        var stage = "connecting"
        var timings: [String] = []
        do {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await session.open()
                guard await stillValid() else { throw CancellationError() }
                try Task.checkCancellation()
                timings.append("connected \((clock.now - started).milliseconds) ms")
                stage = "signing in"
                try await session.handshakeAndAuthenticate(username: username, password: password)
                timings.append("signed in \((clock.now - started).milliseconds) ms")
                stage = "typing"
                for (index, step) in steps.enumerated() {
                    switch step {
                    case .keys(let events):
                        // Authentication and the cold server's warm-up can outlast a prompt.
                        // No key (including Return) is valid for a different input target.
                        guard await stillValid() else { throw CancellationError() }
                        try Task.checkCancellation()
                        let data = Data(events.flatMap(\.bytes))
                        // Only the explicit final Return, never a newline inside the password.
                        // Claim the socket in the write completion, before the task resumes:
                        // the unlock notification can cancel typing immediately after Return.
                        if wakeLockScreen, pressReturn, let onLockScreenReturn,
                           index == steps.count - 2, events == tap(returnKeysym) {
                            try await session.send(data, finish: finished)
                            transferred = true
                            await onLockScreenReturn(IdleConnection(session))
                            return // no closing pause or further input on an idle socket
                        }
                        try await session.send(data)
                    case .pause(let pause): try await Task.sleep(for: pause)
                    }
                }
            } onCancel: {
                if finished.claim() { session.close() }
            }
            timings.append("typed \((clock.now - started).milliseconds) ms")
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            // The watchdog got there first: the error is only the socket it closed.
            let failure: any Error = finished.claim() ? error : TypeError.timedOut
            log.warning("Screen Sharing at \(host, privacy: .private(mask: .hash)) failed while \(stage, privacy: .public) after \((clock.now - started).milliseconds) ms: \(failure)")
            throw failure
        }
        _ = finished.claim()
        log.info("Screen Sharing at \(host, privacy: .private(mask: .hash)): \(timings.joined(separator: ", "), privacy: .public); lock screen wake \(wakeLockScreen)")
    }

    /// Checks the credentials without typing anything.
    public static func verify(host: String, port: UInt16 = defaultPort, username: String, password: String) async throws {
        try await type("", pressReturn: false, host: host, port: port, username: username, password: password)
    }

    // MARK: Key events

    struct KeyEvent: Equatable {
        var keysym: UInt32
        var down: Bool
        var bytes: [UInt8] {
            [4, down ? 1 : 0, 0, 0,
             UInt8(keysym >> 24), UInt8((keysym >> 16) & 0xFF), UInt8((keysym >> 8) & 0xFF), UInt8(keysym & 0xFF)]
        }
    }

    static let shiftKeysym: UInt32 = 0xFFE1
    static let returnKeysym: UInt32 = 0xFF0D
    static let tabKeysym: UInt32 = 0xFF09
    static let backspaceKeysym: UInt32 = 0xFF08
    /// Super_L. Apple's screensharingd reads Super as Command and Meta_L (0xFFE7) as Option, unlike
    /// the X11 servers that treat Meta as Alt; Alt_L is Option too.
    static let commandKeysym: UInt32 = 0xFFEB
    /// Characters that need Shift on a US keyboard. screensharingd maps a keysym to a key code and
    /// types it with whatever modifiers are held, so Shift has to be pressed explicitly.
    static let shiftedCharacters = Set(#"ABCDEFGHIJKLMNOPQRSTUVWXYZ~!@#$%^&*()_+{}|:"<>?"#.unicodeScalars.map(\.value))

    static func keysym(for scalar: Unicode.Scalar) -> UInt32 {
        switch scalar.value {
        case 0x0A, 0x0D: returnKeysym
        case 0x09: tabKeysym
        case 0x20...0x7E, 0xA0...0xFF: scalar.value          // Latin-1 keysyms equal their code points
        default: 0x0100_0000 | scalar.value                   // X11 Unicode keysym
        }
    }

    /// One character's events: a press and release, inside Shift when the character needs it.
    static func keyEvents(for scalar: Unicode.Scalar) -> [KeyEvent] {
        let sym = keysym(for: scalar)
        let press = tap(sym)
        return shiftedCharacters.contains(scalar.value) ? [KeyEvent(keysym: shiftKeysym, down: true)] + press
            + [KeyEvent(keysym: shiftKeysym, down: false)] : press
    }

    static func keyEvents(for text: String, pressReturn: Bool) -> [KeyEvent] {
        text.unicodeScalars.flatMap(keyEvents(for:)) + (pressReturn ? tap(returnKeysym) : [])
    }

    static func tap(_ keysym: UInt32) -> [KeyEvent] {
        [KeyEvent(keysym: keysym, down: true), KeyEvent(keysym: keysym, down: false)]
    }

    // MARK: Pacing

    /// One step of a typing run: keys sent as one write, or a wait.
    enum Step: Equatable {
        case keys([KeyEvent])
        case pause(Duration)
    }

    /// On a cold launch screensharingd's agent reports the cursor position ~20 ms after ServerInit,
    /// which starts a hardcoded 2.0 s local-user priority window in screensharingd where every
    /// key-down event is dropped ("ignore key event"). Waiting past that window lets the first try
    /// land instead of losing every key; a lock screen also drops keys sent faster than it takes
    /// them, so the run sends one character per write and waits before Return and before closing.
    enum Pace {
        static let afterSignIn: Duration = .milliseconds(2200)
        static let afterWake: Duration = .milliseconds(250)
        static let afterClear: Duration = .milliseconds(80)
        static let betweenCharacters: Duration = .milliseconds(20)
        static let beforeReturn: Duration = .milliseconds(40)
        /// The socket closing can drop keys screensharingd hasn't handled yet.
        static let beforeClosing: Duration = .milliseconds(350)
    }

    /// What `type` sends after signing in. Nothing to type means nothing at all (`verify`).
    static func plan(for text: String, pressReturn: Bool, wakeLockScreen: Bool) -> [Step] {
        let characters = text.unicodeScalars.map(keyEvents(for:))
        guard !characters.isEmpty || pressReturn else { return [] }
        var steps: [Step] = [.pause(Pace.afterSignIn)]
        if wakeLockScreen {
            // Shift alone types nothing and dismisses nothing; it brings the password field up.
            steps += [.keys(tap(shiftKeysym)), .pause(Pace.afterWake)]
            // Select all, then delete: if Command didn't take, the "a" is deleted instead.
            steps += [.keys([KeyEvent(keysym: commandKeysym, down: true)] + tap(0x61)
                            + [KeyEvent(keysym: commandKeysym, down: false)] + tap(backspaceKeysym)),
                      .pause(Pace.afterClear)]
        }
        for (index, events) in characters.enumerated() {
            if index > 0 { steps.append(.pause(Pace.betweenCharacters)) }
            steps.append(.keys(events))
        }
        if pressReturn {
            if !characters.isEmpty { steps.append(.pause(Pace.beforeReturn)) }
            steps.append(.keys(tap(returnKeysym)))
        }
        steps.append(.pause(Pace.beforeClosing))
        return steps
    }

    // MARK: ARD authentication (security type 30)

    /// Builds the client's reply to the server's Diffie-Hellman parameters: the AES-encrypted
    /// credentials block followed by the client's public key.
    static func ardResponse(generator: [UInt8], prime: [UInt8], serverPublicKey: [UInt8],
                            username: String, password: String,
                            privateKey: [UInt8]? = nil, padding: [UInt8]? = nil) throws -> [UInt8] {
        // A 256-bit private exponent is the usual choice for finite-field DH (well past the
        // strength of the MD5/AES-128 that follows) and keeps a 4096-bit exchange fast on an iPad.
        let secret = privateKey ?? randomBytes(32)
        guard let clientPublic = ModularExponent.power(base: generator, exponent: secret, modulus: prime),
              let shared = ModularExponent.power(base: serverPublicKey, exponent: secret, modulus: prime)
        else { throw TypeError.protocolError("invalid Diffie-Hellman parameters") }
        let key = Array(Insecure.MD5.hash(data: shared))
        let credentials = credentialsBlock(username: username, password: password, padding: padding ?? randomBytes(128))
        guard let encrypted = aes128ECB(credentials, key: key) else { throw TypeError.protocolError("encryption failed") }
        return encrypted + clientPublic
    }

    /// 64 bytes of NUL-terminated UTF-8 username, then 64 of password; unused bytes are random.
    static func credentialsBlock(username: String, password: String, padding: [UInt8]) -> [UInt8] {
        var block = Array(padding.prefix(128))
        block += [UInt8](repeating: 0, count: 128 - block.count)
        for (offset, value) in [(0, username), (64, password)] {
            let utf8 = Array(value.utf8.prefix(63))
            block.replaceSubrange(offset..<(offset + utf8.count), with: utf8)
            block[offset + utf8.count] = 0
        }
        return block
    }

    static func aes128ECB(_ input: [UInt8], key: [UInt8]) -> [UInt8]? {
        var output = [UInt8](repeating: 0, count: input.count + kCCBlockSizeAES128)
        var written = 0
        let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                             key, key.count, nil, input, input.count, &output, output.count, &written)
        guard status == kCCSuccess else { return nil }
        return Array(output.prefix(written))
    }

    static func randomBytes(_ count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return bytes
    }
}

/// A byte-exact RFB reader/writer over one NWConnection.
private final class RFBConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "vantage.screensharing")

    init(host: String, port: UInt16) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? 5900,
                                  using: NWParameters(tls: nil, tcp: tcp))
    }

    func open() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let once = OnceFlag()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.claim() { continuation.resume() }
                case .failed(let error), .waiting(let error):
                    if once.claim() { continuation.resume(throwing: ScreenSharingTyper.TypeError.unreachable(error.localizedDescription)) }
                case .cancelled:
                    if once.claim() { continuation.resume(throwing: ScreenSharingTyper.TypeError.unreachable("cancelled")) }
                default: break
                }
            }
            connection.start(queue: queue)
        }
    }

    func close() { connection.cancel() }

    func send(_ data: Data, finish: OnceFlag? = nil) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: ScreenSharingTyper.TypeError.unreachable(error.localizedDescription)) }
                else if let finish, !finish.claim() { continuation.resume(throwing: ScreenSharingTyper.TypeError.timedOut) }
                else { continuation.resume() }
            })
        }
    }

    func receive(_ count: Int) async throws -> [UInt8] {
        guard count > 0 else { return [] }
        return try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: ScreenSharingTyper.TypeError.unreachable(error.localizedDescription))
                } else if let data, data.count == count {
                    continuation.resume(returning: Array(data))
                } else {
                    continuation.resume(throwing: ScreenSharingTyper.TypeError.protocolError(isComplete ? "connection closed" : "short read"))
                }
            }
        }
    }

    func receiveU16() async throws -> Int { let b = try await receive(2); return Int(b[0]) << 8 | Int(b[1]) }
    func receiveU32() async throws -> Int {
        let b = try await receive(4)
        return Int(b[0]) << 24 | Int(b[1]) << 16 | Int(b[2]) << 8 | Int(b[3])
    }

    func handshakeAndAuthenticate(username: String, password: String) async throws {
        let greeting = try await receive(12)
        guard greeting.starts(with: Array("RFB ".utf8)) else { throw ScreenSharingTyper.TypeError.notScreenSharing }
        try await send(Data("RFB 003.889\n".utf8))

        let typeCount = Int(try await receive(1)[0])
        guard typeCount > 0 else {
            let reason = String(decoding: try await receive(try receiveLength(try await receiveU32())), as: UTF8.self)
            throw ScreenSharingTyper.TypeError.protocolError(reason)
        }
        let types = try await receive(typeCount)
        guard types.contains(30) else { throw ScreenSharingTyper.TypeError.unsupportedAuthentication(types) }
        try await send(Data([30]))

        let generator = try await receive(2)
        let keyLength = try await receiveU16()
        guard (16...1024).contains(keyLength) else { throw ScreenSharingTyper.TypeError.protocolError("key length \(keyLength)") }
        let prime = try await receive(keyLength)
        let serverKey = try await receive(keyLength)
        let response = try ScreenSharingTyper.ardResponse(generator: generator, prime: prime, serverPublicKey: serverKey,
                                                          username: username, password: password)
        try await send(Data(response))

        let result = try await receiveU32()
        // Apple's 3.889 server sends no reason string after a failure (unlike RFB 3.8), so don't wait for one.
        guard result == 0 else {
            throw ScreenSharingTyper.TypeError.authenticationFailed("Screen Sharing rejected the username or password.")
        }

        try await send(Data([1])) // ClientInit, shared: don't disconnect other viewers
        _ = try await receive(20)  // ServerInit: width, height, pixel format
        _ = try await receive(try receiveLength(try await receiveU32())) // desktop name
    }

    /// A string length the server announced. RFB strings here (a refusal reason, the desktop name)
    /// are a few dozen bytes; a server naming gigabytes is broken or hostile and isn't read.
    private func receiveLength(_ length: Int) throws -> Int {
        guard length <= 4096 else { throw ScreenSharingTyper.TypeError.protocolError("string length \(length)") }
        return length
    }
}

private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

private let log = Log(.login)

private extension Duration {
    var milliseconds: Int { Int(components.seconds) * 1000 + Int(components.attoseconds / 1_000_000_000_000_000) }
}
