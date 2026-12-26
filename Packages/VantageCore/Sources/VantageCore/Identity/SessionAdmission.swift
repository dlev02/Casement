import Foundation

/// Which devices a host trusts and the pairing code it shows: the Keychain-backed trust store on
/// a Mac, an in-memory one in tests. `SessionAdmission` is the only thing that consults it.
public protocol PairingAuthority: AnyObject, Sendable {
    func isTrusted(_ publicKey: Data) -> Bool
    /// Checks a code the device typed; an accepted code is used up.
    func consumePairingCode(_ code: String) -> PairingCheck
    /// Records a device that just paired.
    func trust(_ publicKey: Data, name: String, model: String?)
    /// Whether `id` names the pairing link on show or the live Apple Account pairing secret
    /// (`AccountPairingGate.status`): `.accepted` when it's live, `.unavailable` when not (none,
    /// another, run out), `.paused`/`.locked` while wrong answers keep pairing shut.
    func pairingLinkStatus(id: Data) -> PairingCheck
    /// Checks a device's proof for the link `id` over `clientBytes`: an accepted proof uses the
    /// link (and the code beside it) up; a wrong one burns the link and counts as a wrong code.
    func consumePairingProof(_ proof: Data, linkID: Data, clientBytes: Data) -> PairingCheck
    /// Checks a device's Apple Account pairing proof (`AccountPairing.proof`, id first) over
    /// `clientBytes` (`AccountPairingGate.check`): `.accepted` pairs it; a wrong proof for the live
    /// secret counts as a wrong code; an older secret, the feature off, or a device removed from
    /// this computer is `.unavailable` and counts for nothing.
    func consumeAccountPairingProof(_ proof: Data, clientPublicKey: Data, clientBytes: Data) -> PairingCheck
    /// Records a device that just paired, and how.
    func trust(_ publicKey: Data, name: String, model: String?, method: PairingMethod)
}

public extension PairingAuthority {
    /// A host without pairing links (older stores, test doubles).
    func pairingLinkStatus(id: Data) -> PairingCheck { .unavailable }
    func consumePairingProof(_ proof: Data, linkID: Data, clientBytes: Data) -> PairingCheck { .unavailable }
    /// A host without Apple Account pairing (the Windows host's rules, test doubles).
    func consumeAccountPairingProof(_ proof: Data, clientPublicKey: Data, clientBytes: Data) -> PairingCheck { .unavailable }
    /// A store that doesn't keep how a device paired.
    func trust(_ publicKey: Data, name: String, model: String?, method: PairingMethod) { trust(publicKey, name: name, model: model) }
}

public enum PairingCheck: Sendable, Equatable {
    case accepted
    case incorrect
    /// No code is on show, or it ran out (ten minutes, or five wrong guesses).
    case unavailable
    /// Too many wrong codes in a row: no code is accepted until then (`PairingLockout`).
    case paused(until: Date)
    /// Too many wrong codes since the last pairing: nothing pairs until someone at the computer
    /// allows it again (`PairingLockout`).
    case locked
}

/// Pairing's guard across codes: after `pauseAfter` wrong codes in a row nothing pairs for
/// `pauseLength`, and after `lockAfter` wrong codes with no pairing in between nothing pairs until
/// someone at the computer allows it again. A pairing clears the count. Paired devices are never
/// affected. Codable so the host keeps it across launches (somewhere another program can't
/// quietly reset it); dated by the wall clock for the same reason. Pure: the caller keeps it
/// under the lock that guards `PairingCodes`, passes the clocks, and saves it when `check` says.
public struct PairingLockout: Codable, Sendable, Equatable {
    public static let pauseAfter = 3
    public static let pauseLength: TimeInterval = 5 * 60
    public static let lockAfter = 10

    public enum State: Sendable, Equatable {
        case open
        case paused(until: Date)
        case locked
    }

    /// Wrong codes since the last pause ended or the last pairing.
    public private(set) var missesInARow = 0
    /// Wrong codes since the last pairing (or Allow Pairing Again).
    public private(set) var missesSincePairing = 0
    public private(set) var pausedUntil: Date?
    public private(set) var isLocked = false

    public init() {}

    /// Locked until allowed again: what a host takes a saved lockout it can't read for, so
    /// tampering with it fails closed.
    public static var lockedUntilAllowed: PairingLockout {
        var lockout = PairingLockout()
        lockout.isLocked = true
        lockout.missesSincePairing = lockAfter
        return lockout
    }

    public func state(at now: Date) -> State {
        if isLocked { return .locked }
        // A clock set back can't stretch a pause past its length.
        if let pausedUntil, now < pausedUntil { return .paused(until: min(pausedUntil, now.addingTimeInterval(Self.pauseLength))) }
        return .open
    }

    /// What one typed code did.
    public struct Verdict: Sendable, Equatable {
        public var result: PairingCheck
        /// The code on show was used, expired, burned or withdrawn by this check.
        public var codeCleared: Bool
        /// The lockout changed and should be saved.
        public var changed: Bool
        /// This check paused or locked pairing (the moment to tell someone at the computer).
        public var startedPauseOrLock: Bool
    }

    /// Judges a code the device typed: refused outright while paused or locked; otherwise checked
    /// against the code on show, a miss counted (and the code withdrawn when it pauses or locks
    /// pairing), a pairing clearing the count. A check with no code on show (or one that ran out)
    /// isn't a guess at anything and counts for nothing.
    public mutating func check(_ code: String, codes: inout PairingCodes, now: ContinuousClock.Instant, wallClock: Date) -> Verdict {
        switch state(at: wallClock) {
        case .locked: return Verdict(result: .locked, codeCleared: false, changed: false, startedPauseOrLock: false)
        case .paused(let until): return Verdict(result: .paused(until: until), codeCleared: false, changed: false, startedPauseOrLock: false)
        case .open: break
        }
        if pausedUntil != nil { pausedUntil = nil } // a pause that has ended
        let (result, cleared) = codes.check(code, now: now)
        switch result {
        case .accepted:
            let changed = recordPairing()
            return Verdict(result: .accepted, codeCleared: cleared, changed: changed, startedPauseOrLock: false)
        case .incorrect:
            let result = recordMiss(wallClock: wallClock)
            let withdrawn = result == .incorrect ? false : codes.cancel()
            return Verdict(result: result, codeCleared: cleared || withdrawn, changed: true, startedPauseOrLock: result != .incorrect)
        default:
            return Verdict(result: result, codeCleared: cleared, changed: false, startedPauseOrLock: false)
        }
    }

    /// Counts one wrong answer (a wrong code, or a wrong pairing-link proof): `.incorrect`, or
    /// `.paused`/`.locked` when it shut pairing, in which case the caller withdraws what's on show.
    public mutating func recordMiss(wallClock: Date) -> PairingCheck {
        if case .paused(let until) = state(at: wallClock) { return .paused(until: until) }
        if isLocked { return .locked }
        if pausedUntil != nil { pausedUntil = nil } // a pause that has ended
        missesInARow += 1
        missesSincePairing += 1
        if missesSincePairing >= Self.lockAfter {
            isLocked = true
            missesInARow = 0
            return .locked
        }
        if missesInARow >= Self.pauseAfter {
            let until = wallClock.addingTimeInterval(Self.pauseLength)
            pausedUntil = until
            missesInARow = 0
            return .paused(until: until)
        }
        return .incorrect
    }

    /// A device paired (by code or link): the count starts over. True when that changed anything.
    public mutating func recordPairing() -> Bool {
        let changed = self != PairingLockout()
        self = PairingLockout()
        return changed
    }

    /// Someone at the computer chose Allow Pairing Again: the pause or lock ends and the count
    /// starts over.
    public mutating func allowAgain() {
        self = PairingLockout()
    }
}

/// The six-digit code a computer shows while pairing: made on demand, good for ten minutes and
/// one pairing, burned after five wrong guesses. A fixed code (DEBUG `--pairing-code`) never
/// expires but is still used up by a pairing or burned by guesses. Pure; the caller keeps it
/// under its lock and passes the clock.
public struct PairingCodes: Sendable {
    /// A code is burned after this many wrong guesses, so a peer gets 5 tries in a million.
    public static let maxAttempts = 5
    /// A code shown on the computer stops working after ten minutes.
    public static let lifetime: Duration = .seconds(10 * 60)

    private let fixedCode: String?
    private var active: String?
    private var issuedAt: ContinuousClock.Instant?
    private var failedAttempts = 0

    public init(fixedCode: String? = nil) {
        self.fixedCode = fixedCode
    }

    /// The code on show, if any.
    public var current: String? { active }

    /// Shows a fresh code, replacing any old one.
    @discardableResult
    public mutating func issue(now: ContinuousClock.Instant) -> String {
        let code = fixedCode ?? AuthTranscript.randomPairingCode()
        active = code
        issuedAt = now
        failedAttempts = 0
        return code
    }

    /// Checks a code the device typed. Returns whether the code on show was cleared by this
    /// check (used, expired, or burned), so the caller can tell its UI.
    public mutating func check(_ code: String, now: ContinuousClock.Instant) -> (result: PairingCheck, cleared: Bool) {
        guard let active else { return (.unavailable, false) }
        if fixedCode == nil, let issuedAt, now - issuedAt > Self.lifetime {
            clear()
            return (.unavailable, true)
        }
        guard Self.constantTimeEquals(active, code) else {
            failedAttempts += 1
            if failedAttempts >= Self.maxAttempts {
                clear()
                return (.incorrect, true)
            }
            return (.incorrect, false)
        }
        clear()
        return (.accepted, true)
    }

    /// Withdraws the code on show (Done, or its ten minutes ran out). True when there was one.
    @discardableResult
    public mutating func cancel() -> Bool {
        guard active != nil else { return false }
        clear()
        return true
    }

    private mutating func clear() {
        active = nil
        issuedAt = nil
        failedAttempts = 0
    }

    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        return zip(x, y).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

/// The host side of the handshake: a `hello` becomes a challenge (`begin`), and the device's
/// answer becomes a verdict (`Pending.finish`): the kind of session it may open, or the result
/// that turns it away. Version check, the nonce and transcript the device's build signs
/// (`vantage-auth-v2` with the connection's purpose, or `vantage-auth-v1` from a build without a
/// nonce), signature checks, the pairing code (accepted, wrong, run out; a miss costs the peer a
/// second), the availability check, files-only sessions, the Screen Recording grant, and the
/// capabilities to advertise. Transcripts and messages are byte-for-byte what they were.
///
/// Used by `HostSession` on the Mac and by the client tests' mock hosts, so there is one copy of
/// the host's rules in Swift.
public enum SessionAdmission {
    /// What a device may open.
    public enum Kind: Sendable, Equatable {
        /// A short connection to see whether the computer is reachable and ready; nothing else starts.
        case availabilityCheck
        /// Files without a screen.
        case filesOnly
        case screen
        /// The device is the computer's trackpad and keyboard: input, no picture.
        case inputOnly
        /// Lists windows and streams a single selection without claiming the desktop.
        case window
    }

    public enum Begin: Sendable {
        /// Send this result and end the connection.
        case refused(AuthResult)
        /// Send the challenge and wait for `authenticate`.
        case challenged(Challenge, Pending)
    }

    public enum Outcome: Sendable {
        /// The device is admitted to a session of this kind; `newlyPaired` when it used the code.
        case admitted(Kind, newlyPaired: Bool)
        /// Send this result (after `delay`, which slows down guessing) and end the connection.
        case refused(AuthResult, delay: Duration)
    }

    /// What this host can do, for the result an admitted device receives.
    public struct HostAbilities: Sendable {
        public var platform: HostPlatform?
        public var screenRecordingGranted: Bool
        public var accessibilityGranted: Bool
        public var canManageVirtualDisplay: Bool
        /// Engines the host can run, best first; advertised only to a device that knows them.
        public var dictationEngines: [DictationEngineID]
        /// `HostCapabilities.naturalScroll`; nil when the host doesn't know it.
        public var naturalScroll: Bool?
        /// Input-only sessions and the Pencil's tablet events (Casement Host for Mac).
        public var inputOnlyAndStylus: Bool
        /// Holds video and sound while the device is away (`streamPause`; Casement Host for Mac).
        public var streamPause: Bool
        /// The Apps rail, Fill Windows and text focus (`apps`, `windowFill`, `textFocus`).
        public var appsAndWindows: Bool
        /// Starts Siri (`HostCommand.openSiri`; Casement Host for Mac).
        public var siri: Bool
        /// Opens the Mac's search launcher (`HostCommand.openSearch`; Casement Host for Mac).
        public var search: Bool
        /// Agents are on (`agents`; Casement Host for Mac with Let Agents Use This Mac on).
        public var agents: Bool
        /// Leaves the pointer out of the picture on request (`cursorVisibility`; Casement Host for Mac).
        public var cursorVisibility: Bool
        /// Sends a full-RGB still of a still screen (`stillFrame`; Casement Host for Mac).
        public var stillFrame: Bool
        /// Makes a touchscreen for the streamed display (`touch`; Casement Host for Mac on macOS 27
        /// with the virtual HID entitlement, and not for a device on this same Mac).
        public var touch: Bool
        /// Reports visible window traffic-light rects and performs verified `AXPress` actions
        /// (`windowButtons`; Mac desktop sessions only).
        public var windowButtons: Bool
        public var promptFocus: Bool
        public var appMode: Bool
        /// Accepts live microphone passthrough (`liveMic`; Mac desktop sessions only).
        public var liveMic: Bool
        /// `AuthResult.hostModel`, sent with every `ok`; nil sends none.
        public var model: String?

        public init(platform: HostPlatform?, screenRecordingGranted: Bool, accessibilityGranted: Bool, canManageVirtualDisplay: Bool,
                    dictationEngines: [DictationEngineID], naturalScroll: Bool? = nil, inputOnlyAndStylus: Bool = false,
                    streamPause: Bool = false, appsAndWindows: Bool = false, siri: Bool = false, search: Bool = false, agents: Bool = false,
                    cursorVisibility: Bool = false, stillFrame: Bool = false, touch: Bool = false, windowButtons: Bool = false,
                    promptFocus: Bool = false, appMode: Bool = false,
                    liveMic: Bool = false, model: String? = nil) {
            self.platform = platform
            self.screenRecordingGranted = screenRecordingGranted
            self.accessibilityGranted = accessibilityGranted
            self.canManageVirtualDisplay = canManageVirtualDisplay
            self.dictationEngines = dictationEngines
            self.naturalScroll = naturalScroll
            self.inputOnlyAndStylus = inputOnlyAndStylus
            self.streamPause = streamPause
            self.appsAndWindows = appsAndWindows
            self.siri = siri
            self.search = search
            self.agents = agents
            self.cursorVisibility = cursorVisibility
            self.stillFrame = stillFrame
            self.touch = touch
            self.windowButtons = windowButtons
            self.promptFocus = promptFocus
            self.appMode = appMode
            self.liveMic = liveMic
            self.model = model
        }
    }

    /// A challenge sent, waiting for the device's answer.
    public struct Pending: Sendable {
        public let hello: Hello
        public let kind: Kind
        public let isPaired: Bool
        let hostPublicKey: Data
        let hostNonce: Data
        /// The device's nonce when it sent a valid one (it then signs the v2 transcript).
        let clientNonce: Data?
        /// Both shares when this connection is encrypted (the device then signs the v3 transcript).
        let keyShares: AuthTranscript.KeyShares?
        /// The keys that seal everything after the challenge, for `MessageChannel.send(_:thenEncryptWith:)`;
        /// nil for a connection inside Tailscale.
        public let sessionKeys: SessionKeys?
        /// Where the connection came from: off Tailscale an unpaired device pairs only with the link.
        let peer: PeerReach

        /// Checks the signature and, for an unpaired device, the pairing code.
        public func finish(_ auth: Authenticate, pairing: any PairingAuthority, now: Date = Date()) -> Outcome {
            let signatureValid = if let clientNonce {
                AuthTranscript.verifyClient(signature: auth.signature, clientNonce: clientNonce, hostNonce: hostNonce, hostPublicKey: hostPublicKey,
                                            clientPublicKey: hello.clientPublicKey, purpose: AuthPurpose(hello: hello), keyShares: keyShares)
            } else {
                AuthTranscript.verify(signature: auth.signature, nonce: hostNonce, hostPublicKey: hostPublicKey, clientPublicKey: hello.clientPublicKey)
            }
            guard signatureValid else { return .refused(AuthResult(status: .badSignature), delay: .zero) }
            // `isPaired` is what the trust store said at the hello. A device removed since then
            // (its challenge was still out) is no longer paired, whatever it was a moment ago.
            if isPaired, !pairing.isTrusted(hello.clientPublicKey) {
                return .refused(AuthResult(status: .denied, message: "This device was removed from the Mac."), delay: .zero)
            }
            var newlyPaired = false
            // A proof is over exactly what the device signed.
            let clientBytes = clientNonce.map {
                AuthTranscript.clientBytes(clientNonce: $0, hostNonce: hostNonce, hostPublicKey: hostPublicKey,
                                           clientPublicKey: hello.clientPublicKey, purpose: AuthPurpose(hello: hello), keyShares: keyShares)
            }
            if !isPaired, let proof = auth.pairingProof, proof.count == AccountPairing.proofLength, let clientBytes {
                // Apple Account pairing: the secret came from the person's iCloud Keychain. Anything
                // short of a pairing falls back to what an unpaired device meets anyway (the code
                // over Tailscale, the pairing link elsewhere), so a stale secret costs nothing.
                let fallback = peer == .privateNetwork
                    ? AuthResult(status: .denied, message: "Scan the pairing QR code on the Mac again, or pair over Tailscale.")
                    : AuthResult(status: .pairingRequired, message: "Enter the pairing code shown on the Mac")
                switch pairing.consumeAccountPairingProof(proof, clientPublicKey: hello.clientPublicKey, clientBytes: clientBytes) {
                case .accepted:
                    pairing.trust(hello.clientPublicKey, name: hello.clientName, model: hello.deviceModel, method: .appleAccount)
                    newlyPaired = true
                case .incorrect:
                    return .refused(fallback, delay: .seconds(1))
                case .unavailable:
                    return .refused(fallback, delay: .zero)
                case .paused(let until):
                    return .refused(SessionAdmission.pausedResult(until: until, now: now), delay: .seconds(1))
                case .locked:
                    return .refused(SessionAdmission.lockedResult, delay: .seconds(1))
                }
            } else if !isPaired, let proof = auth.pairingProof, let linkID = hello.pairingLink, let clientBytes {
                switch pairing.consumePairingProof(proof, linkID: linkID, clientBytes: clientBytes) {
                case .accepted:
                    pairing.trust(hello.clientPublicKey, name: hello.clientName, model: hello.deviceModel, method: .link)
                    newlyPaired = true
                case .incorrect:
                    // `denied`, not `badPairingCode`: there's no code to type again; the link is gone.
                    return .refused(AuthResult(status: .denied, message: "That pairing code didn't work. Show a new one on the Mac."), delay: .seconds(1))
                case .unavailable:
                    return .refused(AuthResult(status: .denied, message: "That pairing code has expired. Show a new one on the Mac."), delay: .seconds(1))
                case .paused(let until):
                    return .refused(SessionAdmission.pausedResult(until: until, now: now), delay: .seconds(1))
                case .locked:
                    return .refused(SessionAdmission.lockedResult, delay: .seconds(1))
                }
            } else if !isPaired, peer == .privateNetwork {
                // Off Tailscale the six-digit code is refused without being checked, so it neither
                // burns the code on show nor counts toward the lockout: twenty bits can't survive a
                // device in the middle there.
                return .refused(AuthResult(status: .denied, message: "Scan the pairing QR code on the Mac again, or pair over Tailscale."),
                                delay: .zero)
            } else if !isPaired {
                guard let code = auth.pairingCode else {
                    return .refused(AuthResult(status: .pairingRequired, message: "Enter the pairing code shown on the Mac"), delay: .zero)
                }
                switch pairing.consumePairingCode(code) {
                case .accepted:
                    pairing.trust(hello.clientPublicKey, name: hello.clientName, model: hello.deviceModel, method: .code)
                    newlyPaired = true
                case .incorrect:
                    // Slow down guessing; the code is also burned after a few misses.
                    return .refused(AuthResult(status: .badPairingCode, message: "Incorrect pairing code. Try the code shown on the Mac."), delay: .seconds(1))
                case .unavailable:
                    return .refused(AuthResult(status: .badPairingCode,
                                               message: "That pairing code has expired. On the Mac, choose Show Pairing Code and enter the new one."), delay: .seconds(1))
                // `denied` with a message: the device shows it with Retry rather than asking for
                // another code (`badPairingCode` would put the code prompt straight back).
                case .paused(let until):
                    return .refused(SessionAdmission.pausedResult(until: until, now: now), delay: .seconds(1))
                case .locked:
                    return .refused(SessionAdmission.lockedResult, delay: .seconds(1))
                }
            }
            if kind == .filesOnly, hello.features?.fileTransfer != true {
                return .refused(AuthResult(status: .denied, message: "Nothing to do on this connection."), delay: .zero)
            }
            return .admitted(kind, newlyPaired: newlyPaired)
        }
    }

    // `denied` with a message: the device shows it with Retry rather than asking for another code
    // (`badPairingCode` would put the code prompt straight back).
    static func pausedResult(until: Date, now: Date) -> AuthResult {
        // Up to the next minute, less a second's slack for the moment the check took.
        let minutes = max(1, Int(((until.timeIntervalSince(now) - 1) / 60).rounded(.up)))
        return AuthResult(status: .denied, message: minutes == 1
            ? "Too many wrong pairing codes. Pairing with the Mac is paused; try again in a minute."
            : "Too many wrong pairing codes. Pairing with the Mac is paused; try again in \(minutes) minutes.")
    }

    /// The minutes `pausedResult` said pairing stays paused, read back from its words on the
    /// device (the answer has no field for it); nil for any other message.
    public static func pausedMinutes(in message: String) -> Int? {
        guard message.hasPrefix("Too many wrong pairing codes. Pairing with the Mac is paused") else { return nil }
        if message.hasSuffix("try again in a minute.") { return 1 }
        let words = message.split(separator: " ")
        guard let index = words.lastIndex(of: "minutes."), index > 0 else { return nil }
        return Int(words[index - 1])
    }

    public static let lockedResult = AuthResult(status: .denied,
                                         message: "Too many wrong pairing codes. On the Mac, choose Allow Pairing Again in Casement Host, then show a new code.")

    /// Answers a `hello`: a refusal for the wrong protocol version, else the challenge (signed
    /// over the device's nonce when it sent one) and what to remember until the device answers.
    /// `peerTailnetName` is looked up only for a screen session (it costs a subprocess).
    ///
    /// `peer` is where the connection came from. Outside Tailscale (`PeerReach.privateNetwork`)
    /// nothing else protects the stream, so the device must offer a key share, the challenge
    /// answers it and everything after is sealed, and the six-digit code is refused: a first
    /// pairing there could be answered by a device in the middle (the device has no key to compare
    /// yet). Only a device already paired, or one naming the live pairing link or Apple Account
    /// pairing secret (`linkStatus`, the trust store's answer for `Hello.pairingLink`), gets a
    /// challenge; the link or the person's iCloud Keychain carried the host's key to the device,
    /// which proves it holds the secret in `authenticate`.
    public static func begin(hello: Hello, identity: DeviceIdentity, hostName: String, hostVersion: String = "1.0", platform: HostPlatform?,
                             isPaired: Bool, peer: PeerReach = .tailnet, linkStatus: PairingCheck = .unavailable,
                             peerTailnetName: () -> String? = { nil }, nonce: Data = AuthTranscript.randomNonce(), now: Date = Date()) throws -> Begin {
        guard hello.protocolVersion == VantageProtocol.version else {
            return .refused(AuthResult(status: .versionMismatch, message: "Protocol \(VantageProtocol.version) required"))
        }
        let kind: Kind = switch AuthPurpose(hello: hello) {
        case .probe: .availabilityCheck
        case .files: .filesOnly
        case .window: .window
        case .screen: hello.features?.inputOnly == true ? .inputOnly : .screen
        }
        // A client that sent a nonce wants proof this challenge comes from the holder of the host
        // key, and signs the transcript that binds both nonces and the connection's purpose. One
        // that didn't (an older Casement) signs the older transcript; the host still takes that.
        let clientNonce = hello.clientNonce.flatMap { $0.count == AuthTranscript.nonceLength ? $0 : nil }
        if hello.features?.windowSharing == true,
           kind != .window || hello.features?.inputOnly == true || clientNonce == nil || platform != .macOS {
            return .refused(AuthResult(status: .denied, message: "Open a window with an up-to-date copy of Casement Host on a Mac."))
        }
        // A share is answered only off the tailnet: inside it WireGuard already seals the stream.
        let clientShare = hello.clientKeyShare.flatMap { $0.count == SessionCrypto.shareLength ? $0 : nil }
        let hostShare = peer.encryptsWhenOffered && clientNonce != nil ? clientShare.map { _ in SessionKeyShare() } : nil
        if peer == .privateNetwork {
            guard hostShare != nil else {
                return .refused(AuthResult(status: .denied, message: "Update Casement on this device to connect over the local network."))
            }
            if !isPaired {
                switch linkStatus {
                case .accepted: break
                case .paused(let until): return .refused(pausedResult(until: until, now: now))
                case .locked: return .refused(lockedResult)
                default:
                    return .refused(AuthResult(status: .denied, message: hello.pairingLink == nil
                        ? "Pair this device over Tailscale, or scan the pairing QR code on the Mac."
                        : "That pairing code has expired. Show a new one on the Mac."))
                }
            }
        }
        let keyShares = clientShare.flatMap { client in hostShare.map { AuthTranscript.KeyShares(client: client, host: $0.publicShare) } }
        let hostSignature = try clientNonce.map { clientNonce in
            try identity.sign(AuthTranscript.hostBytes(clientNonce: clientNonce, hostNonce: nonce, hostPublicKey: identity.publicKeyData,
                                                       clientPublicKey: hello.clientPublicKey, keyShares: keyShares))
        }
        let sessionKeys = try hostShare.flatMap { share in
            try clientNonce.flatMap { clientNonce in
                try clientShare.map {
                    try share.sessionKeys(peerShare: $0, role: .host, clientNonce: clientNonce, hostNonce: nonce,
                                          hostPublicKey: identity.publicKeyData, clientPublicKey: hello.clientPublicKey)
                }
            }
        }
        let challenge = Challenge(hostName: hostName, hostVersion: hostVersion, hostPublicKey: identity.publicKeyData, nonce: nonce, isPaired: isPaired,
                                  peerTailnetName: kind == .screen || kind == .inputOnly ? peerTailnetName() : nil, hostPlatform: platform,
                                  hostSignature: hostSignature, hostKeyShare: keyShares?.host, windowSharing: kind == .window ? true : nil)
        return .challenged(challenge, Pending(hello: hello, kind: kind, isPaired: isPaired, hostPublicKey: identity.publicKeyData,
                                              hostNonce: nonce, clientNonce: clientNonce, keyShares: keyShares, sessionKeys: sessionKeys, peer: peer))
    }

    /// The result an admitted availability check receives before the connection ends.
    public static func availabilityResult(host: HostAbilities) -> AuthResult {
        AuthResult(status: .ok, readiness: HostReadiness(screenRecordingGranted: host.screenRecordingGranted,
                                                         accessibilityGranted: host.accessibilityGranted),
                   hostModel: host.model)
    }

    /// Why an input-only session can't open on this host right now, or nil: it needs only the
    /// Accessibility grant that lets the host post events.
    public static func inputOnlyRefusal(host: HostAbilities) -> AuthResult? {
        guard host.inputOnlyAndStylus else {
            return AuthResult(status: .denied, message: "Update Casement Host to use this device as a trackpad and keyboard.")
        }
        guard host.accessibilityGranted else {
            return AuthResult(status: .denied,
                              message: "On the Mac, allow Casement Host under Accessibility in System Settings → Privacy & Security, then retry.")
        }
        return nil
    }

    /// Why a screen session can't open on this host right now, or nil.
    public static func screenRefusal(host: HostAbilities) -> AuthResult? {
        guard host.screenRecordingGranted else {
            return AuthResult(status: .denied,
                              message: "On the Mac, grant Screen Recording to Casement Host in System Settings → Privacy & Security, then reopen Casement Host and retry.")
        }
        return nil
    }

    /// What an admitted device is told the host can do. Dictation kinds are new, so they're
    /// advertised only to a device that said it knows them; a file channel only to one that can open it.
    public static func capabilities(for kind: Kind, hello: Hello, host: HostAbilities) -> HostCapabilities {
        switch kind {
        case .availabilityCheck:
            return HostCapabilities(codecs: [], canManageVirtualDisplay: false, clipboard: false, maxFPS: 0, platform: host.platform)
        case .filesOnly:
            return HostCapabilities(codecs: [], canManageVirtualDisplay: false, clipboard: false, maxFPS: 0,
                                    fileTransfer: true, filesOnlySessions: true, platform: host.platform)
        case .window:
            let files = hello.features?.fileTransfer == true
            return HostCapabilities(codecs: [.hevc, .h264], canManageVirtualDisplay: false, clipboard: true, maxFPS: 120,
                                    audio: hello.features?.macAudio == true ? true : nil,
                                    fileTransfer: files ? true : nil, filesOnlySessions: files ? true : nil,
                                    platform: host.platform, naturalScroll: host.naturalScroll, streamPause: true,
                                    cursorVisibility: host.cursorVisibility ? true : nil,
                                    stillFrame: host.stillFrame ? true : nil, windowSharing: true)
        case .screen:
            let takesFiles = hello.features?.fileTransfer == true
            // Audio rides on the Screen Recording grant, so a session that got this far can always offer it.
            return HostCapabilities(codecs: [.hevc, .h264], canManageVirtualDisplay: host.canManageVirtualDisplay, clipboard: true, maxFPS: 120,
                                    dictationEngines: hello.features?.dictation == true ? host.dictationEngines : nil,
                                    audio: true, fileTransfer: takesFiles ? true : nil, filesOnlySessions: takesFiles ? true : nil,
                                    platform: host.platform, curtain: true, naturalScroll: host.naturalScroll,
                                    inputOnlySessions: host.inputOnlyAndStylus ? true : nil, stylus: host.inputOnlyAndStylus ? true : nil,
                                    streamPause: host.streamPause ? true : nil,
                                    apps: host.appsAndWindows ? true : nil, windowFill: host.appsAndWindows ? true : nil,
                                    textFocus: host.appsAndWindows ? true : nil, siri: host.siri ? true : nil,
                                    search: host.search ? true : nil,
                                    agents: host.agents ? true : nil, cursorVisibility: host.cursorVisibility ? true : nil,
                                    stillFrame: host.stillFrame ? true : nil, touch: host.touch ? true : nil,
                                    touchTimestamps: host.touch ? true : nil,
                                    windowButtons: host.windowButtons ? true : nil,
                                    promptFocus: host.platform == .macOS && host.promptFocus ? true : nil,
                                    appMode: host.platform == .macOS && host.appMode ? true : nil,
                                    liveMic: host.liveMic && hello.features?.liveMic == true ? true : nil)
        case .inputOnly:
            // No picture: no codecs, display fitting, audio, curtain or Pencil canvas.
            return HostCapabilities(codecs: [], canManageVirtualDisplay: false, clipboard: true, maxFPS: 0,
                                    dictationEngines: hello.features?.dictation == true ? host.dictationEngines : nil,
                                    platform: host.platform, inputOnlySessions: true,
                                    siri: host.siri ? true : nil, search: host.search ? true : nil)
        }
    }
}
