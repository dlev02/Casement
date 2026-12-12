import CryptoKit
import Foundation
import Synchronization

/// A guest link and its one-window room are independent of Casement device identities.
/// Only the fragment has the bearer secret. The server gets a digest as the room name.
nonisolated final class GuestLink: Sendable {
    enum Failure: Error { case server, key, invalid, ended }

    let origin: String
    let endpoint: URL
    let duration: Int
    private let secret = SymmetricKey(size: .bits256)
    // A single-use challenge response. The browser key exchange never needs this key.
    private let publishKey: Mutex<SymmetricKey?>

    init(server: String, key: String, duration: Int) throws {
        var origin = server.trimmingCharacters(in: .whitespacesAndNewlines)
        if origin.hasSuffix("/") { origin.removeLast() }
        guard let parts = URLComponents(string: origin), let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty, (1...65535).contains(parts.port ?? 443),
              let base = parts.url, base.absoluteString == origin, [3600, 86400, 604800].contains(duration)
        else { throw Failure.server }
        var socket = parts
        if parts.scheme == "https" {
            socket.scheme = "wss"
        } else {
            #if DEBUG && !SWIFT_PACKAGE
            guard parts.scheme == "http", host == "127.0.0.1", HostOptions.shared.syntheticCapture else { throw Failure.server }
            socket.scheme = "ws"
            #else
            throw Failure.server
            #endif
        }
        socket.path = "/publish"
        guard let endpoint = socket.url else { throw Failure.server }
        guard let bytes = Data(guestKey: key.trimmingCharacters(in: .whitespacesAndNewlines)) else { throw Failure.key }
        self.origin = origin
        self.endpoint = endpoint
        self.duration = duration
        self.publishKey = Mutex(SymmetricKey(data: bytes))
    }

    /// The helper prints a private setup code, distinct from a guest invitation.
    /// Display only a validated host. A malformed paste may contain a secret anywhere.
    static func quickSetup(_ code: String) -> (origin: String, key: String)? {
        guard code.utf8.count <= 512 else { return nil }
        let parts = code.split(whereSeparator: { $0.isWhitespace })
        guard parts.count == 3, parts[0] == "casement-relay",
              let url = URLComponents(string: String(parts[1])), let host = url.host,
              host.hasSuffix(".ts.net"), let port = url.port, port == 8443 || port == 10000,
              host.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 }),
              parts[1] == "https://\(host):\(port)", Data(guestKey: String(parts[2])) != nil else { return nil }
        return (String(parts[1]), String(parts[2]))
    }

    var address: String { origin + "/#v1." + secret.withUnsafeBytes { Data($0).guestEncoded } }

    func registration(challenge: String) throws -> String {
        guard Data(guestKey: challenge) != nil else { throw Failure.invalid }
        let room = secret.withUnsafeBytes { Data(SHA256.hash(data: $0)).guestEncoded }
        let message = Data("Casement publish v1\n\(challenge)\n\(room)\n\(duration)".utf8)
        let proof = try publishKey.withLock { stored in
            guard let key = stored else { throw Failure.invalid }
            stored = nil
            return HMAC<SHA256>.authenticationCode(for: message, using: key)
        }
        return "\(room).\(duration).\(Data(proof).guestEncoded)"
    }

    func admit(_ response: Data, to invitation: P256.KeyAgreement.PrivateKey) throws -> GuestCipher {
        try Self.admit(response, to: invitation, secret: secret)
    }

    /// Both the browser and the host check the same public handshake vector.
    static func admit(_ response: Data, to invitation: P256.KeyAgreement.PrivateKey, secret: SymmetricKey) throws -> GuestCipher {
        guard response.count == 97 else { throw Failure.invalid }
        let remote = response.prefix(65)
        let publicKey = try P256.KeyAgreement.PublicKey(x963Representation: remote)
        let transcript = invitation.publicKey.x963Representation + remote
        func info(_ label: String) -> Data { Data("Casement guest v1 \(label)".utf8) + transcript }
        guard HMAC<SHA256>.isValidAuthenticationCode(response.suffix(32), authenticating: info("proof"), using: secret)
        else { throw Failure.invalid }
        let shared = try invitation.sharedSecretFromKeyAgreement(with: publicKey)
        func derive(_ label: String, bytes: Int = 32) -> SymmetricKey {
            secret.withUnsafeBytes { salt in
                shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(salt), sharedInfo: info(label), outputByteCount: bytes)
            }
        }
        let number = derive("code", bytes: 4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian } % 1_000_000
        return GuestCipher(send: derive("host"), receive: derive("viewer"), code: String(format: "%06u", number))
    }
}

/// Each direction has its own fresh key. An ordered WebSocket carries ciphertext and tag.
/// Both ends count records, so the wrong browser, reordered data and repeats fail closed.
nonisolated final class GuestCipher {
    let code: String
    private let send: SymmetricKey
    private let receive: SymmetricKey
    private var sent: UInt32 = 0
    private var read: UInt32 = 0

    init(send: SymmetricKey, receive: SymmetricKey, code: String) {
        self.send = send
        self.receive = receive
        self.code = code
    }

    private func nonce(_ serial: UInt32) throws -> AES.GCM.Nonce {
        guard serial < .max else { throw GuestLink.Failure.ended }
        return try AES.GCM.Nonce(data: Data(repeating: 0, count: 8) + serial.guestBytes)
    }

    func seal(_ message: Data) throws -> Data {
        let box = try AES.GCM.seal(message, using: send, nonce: nonce(sent))
        sent += 1
        return box.ciphertext + box.tag
    }

    func open(_ message: Data) throws -> Data {
        guard (17...25).contains(message.count) else { throw GuestLink.Failure.invalid }
        let box = try AES.GCM.SealedBox(nonce: nonce(read), ciphertext: message.dropLast(16), tag: message.suffix(16))
        let plain = try AES.GCM.open(box, using: receive)
        read += 1
        return plain
    }
}

nonisolated extension UInt32 {
    var guestBytes: Data { withUnsafeBytes(of: bigEndian) { Data($0) } }
}

private nonisolated extension Data {
    var guestEncoded: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    init?(guestKey: String) {
        guard guestKey.utf8.count == 43 else { return nil }
        let raw = guestKey.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "="
        guard let data = Data(base64Encoded: raw), data.count == 32, data.guestEncoded == guestKey else { return nil }
        self = data
    }
}
