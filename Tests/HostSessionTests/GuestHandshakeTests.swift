import CryptoKit
import Foundation
import Testing
@testable import VantageHostSession

/// One public example shared with the actual browser viewer (Tests/GuestHandshake/viewer.mjs).
/// The test P-256 private scalars are 1 and 2. The link secret is the byte sequence 0…31.
@Test func guestHandshakeMatchesBrowser() throws {
    struct Vector: Decodable {
        let host, response, ready, ping, reply: Data
        let code: String
    }
    let path = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "GuestHandshake/guest-v1.json")
    let vector = try JSONDecoder().decode(Vector.self, from: Data(contentsOf: path))
    let key = SymmetricKey(data: Data(0..<32))
    let host = try P256.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: 0, count: 31) + [1])
    #expect(host.publicKey.x963Representation == vector.host)
    var invalid = vector.response
    invalid[invalid.count - 1] ^= 1
    #expect(throws: GuestLink.Failure.invalid) { try GuestLink.admit(invalid, to: host, secret: key) }
    let cipher = try GuestLink.admit(vector.response, to: host, secret: key)
    #expect(cipher.code == vector.code)
    #expect(try cipher.seal(Data([2, 0, 0]) + UInt32(3_600_000).guestBytes) == vector.ready)
    #expect(try cipher.seal(Data([4])) == vector.ping)
    #expect(try cipher.open(vector.reply) == Data([17]))
    #expect(throws: (any Error).self) { try cipher.open(vector.reply) }
}
