import CryptoKit
import Foundation

/// The pairing link Casement Host shows while pairing, as a QR code and behind Copy Link:
///
/// `vantage://pair?v=1&k=<host key>&i=<link id>&s=<secret>&n=<name>&os=<platform>&p=<port>&t=<tailnet name>&a=<private addresses>`
///
/// (binary fields base64url without padding; `t` and `a` only when the host has them). It carries
/// the computer's Ed25519 key, which the device pins before it connects, so nobody on the network
/// can stand in for the computer, and a 256-bit one-time secret the device never sends: it proves
/// it saw the link with an HMAC over the exact handshake it signs (`proof`). The link id lets the
/// host find the link on show before it issues a challenge. Works off Tailscale, where the
/// six-digit code doesn't; one pairing, ten minutes, burned by one wrong proof (`PairingLinks`).
public struct PairingLink: Sendable, Equatable, Identifiable {
    public static let version = 1
    public static let idLength = 8
    public static let secretLength = 32
    public static let proofLength = 32

    public var hostPublicKey: Data
    public var id: Data
    public var secret: Data
    /// The computer's name as Casement Host shows it.
    public var name: String
    public var platform: HostPlatform
    public var port: UInt16
    /// The computer's MagicDNS name, when Tailscale is running there.
    public var tailnetName: String?
    /// Its own private addresses, while Local and VPN Connections is on.
    public var privateAddresses: [String]

    public init(hostPublicKey: Data, id: Data, secret: Data, name: String, platform: HostPlatform, port: UInt16,
                tailnetName: String? = nil, privateAddresses: [String] = []) {
        self.hostPublicKey = hostPublicKey
        self.id = id
        self.secret = secret
        self.name = name
        self.platform = platform
        self.port = port
        self.tailnetName = tailnetName
        self.privateAddresses = privateAddresses
    }

    /// A fresh id and secret from the system's random source.
    public static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes)
    }

    // MARK: The proof

    static let keyInfo = Data("casement-pair-link-v1".utf8)
    static let proofDomain = Data("casement-pair-proof-v1".utf8)

    /// `HMAC-SHA256(HKDF-SHA256(ikm: secret, salt: id, info: "casement-pair-link-v1", 32), "casement-pair-proof-v1" ‖ clientBytes)`,
    /// where `clientBytes` is exactly what the device signs (`AuthTranscript.clientBytes`): both
    /// nonces, both identity keys, the purpose and, off Tailscale, both key shares. Bound to this
    /// connection, so a proof recorded on one is useless on another.
    public static func proof(secret: Data, id: Data, clientBytes: Data) -> Data {
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: id, info: keyInfo, outputByteCount: 32)
        var message = proofDomain
        message.append(clientBytes)
        return Data(HMAC<SHA256>.authenticationCode(for: message, using: key))
    }

    /// Checks a proof in constant time.
    public static func verify(proof: Data, secret: Data, id: Data, clientBytes: Data) -> Bool {
        let expected = Self.proof(secret: secret, id: id, clientBytes: clientBytes)
        guard proof.count == expected.count else { return false }
        return zip(proof, expected).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    // MARK: The link

    public var url: URL {
        var components = URLComponents()
        components.scheme = "vantage"
        components.host = "pair"
        var items = [URLQueryItem(name: "v", value: String(Self.version)),
                     URLQueryItem(name: "k", value: Self.base64url(hostPublicKey)),
                     URLQueryItem(name: "i", value: Self.base64url(id)),
                     URLQueryItem(name: "s", value: Self.base64url(secret)),
                     URLQueryItem(name: "n", value: name),
                     URLQueryItem(name: "os", value: platform.rawValue),
                     URLQueryItem(name: "p", value: String(port))]
        if let tailnetName, !tailnetName.isEmpty { items.append(URLQueryItem(name: "t", value: tailnetName)) }
        if !privateAddresses.isEmpty { items.append(URLQueryItem(name: "a", value: privateAddresses.joined(separator: ","))) }
        components.queryItems = items
        return components.url!
    }

    /// Reads a pairing link (pasted text may have spaces around it); nil for anything else, a
    /// newer version, or a field of the wrong size.
    public init?(url: URL) {
        guard url.scheme?.lowercased() == "vantage", url.host?.lowercased() == "pair",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard value("v") == String(Self.version),
              let key = value("k").flatMap(Self.data(base64url:)), key.count == 32,
              let id = value("i").flatMap(Self.data(base64url:)), id.count == Self.idLength,
              let secret = value("s").flatMap(Self.data(base64url:)), secret.count == Self.secretLength,
              let port = value("p").flatMap(UInt16.init), port > 0 else { return nil }
        let name = (value("n") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.init(hostPublicKey: key, id: id, secret: secret, name: name.isEmpty ? "Mac" : String(name.prefix(64)),
                  platform: HostPlatform(rawValue: value("os") ?? "macos"), port: port,
                  tailnetName: value("t").flatMap { $0.isEmpty ? nil : $0 },
                  privateAddresses: (value("a") ?? "").split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
                      .filter { !$0.isEmpty }.prefix(4).map { $0 })
    }

    /// Reads a link from pasted text.
    public init?(text: String) {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        self.init(url: url)
    }

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func data(base64url: String) -> Data? {
        var text = base64url.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while text.count % 4 != 0 { text.append("=") }
        return Data(base64Encoded: text)
    }
}

/// The pairing link on show on a host, beside the six-digit code: made on demand with it, good
/// for ten minutes and one pairing, and burned by a single wrong proof (with 256 bits behind it,
/// a wrong proof is a bug or an attack, never a typo). Pure; the caller keeps it under the lock
/// that guards `PairingCodes` and passes the clock.
public struct PairingLinks: Sendable {
    public static let lifetime = PairingCodes.lifetime

    private var active: (id: Data, secret: Data, issuedAt: ContinuousClock.Instant)?
    /// A DEBUG test host's link never expires (like its fixed code).
    private let neverExpires: Bool

    public init(neverExpires: Bool = false) {
        self.neverExpires = neverExpires
    }

    /// Makes a fresh id and secret, replacing any link on show.
    public mutating func issue(now: ContinuousClock.Instant) -> (id: Data, secret: Data) {
        let id = PairingLink.randomBytes(PairingLink.idLength), secret = PairingLink.randomBytes(PairingLink.secretLength)
        active = (id, secret, now)
        return (id, secret)
    }

    /// The id and secret on show, if any.
    public var current: (id: Data, secret: Data)? { active.map { ($0.id, $0.secret) } }

    /// Whether `id` names the link on show and it's still live (`.accepted`), else `.unavailable`.
    public mutating func status(of id: Data, now: ContinuousClock.Instant) -> PairingCheck {
        guard let active, Self.equal(active.id, id) else { return .unavailable }
        if !neverExpires, now - active.issuedAt > Self.lifetime {
            self.active = nil
            return .unavailable
        }
        return .accepted
    }

    /// Checks a proof for the link `id` over `clientBytes`: right uses the link up; wrong burns it.
    public mutating func consume(proof: Data, id: Data, clientBytes: Data, now: ContinuousClock.Instant) -> PairingCheck {
        guard status(of: id, now: now) == .accepted, let active else { return .unavailable }
        self.active = nil
        return PairingLink.verify(proof: proof, secret: active.secret, id: active.id, clientBytes: clientBytes) ? .accepted : .incorrect
    }

    /// Withdraws the link (Done, New Code, a pairing, a pause). True when there was one.
    @discardableResult
    public mutating func cancel() -> Bool {
        guard active != nil else { return false }
        active = nil
        return true
    }

    private static func equal(_ a: Data, _ b: Data) -> Bool {
        a.count == b.count && zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}
