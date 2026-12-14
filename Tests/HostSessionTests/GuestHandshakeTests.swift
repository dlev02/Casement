import CoreGraphics
import CryptoKit
import Foundation
import Testing
import VantageCore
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

@Test func guestCipherAcceptsWebCodecsViewerMessages() throws {
    let viewerToHost = SymmetricKey(size: .bits256)
    let hostToViewer = SymmetricKey(size: .bits256)
    let viewer = GuestCipher(send: viewerToHost, receive: hostToViewer, code: "123456")
    let host = GuestCipher(send: hostToViewer, receive: viewerToHost, code: "123456")

    // Capability announcement (type 18, 2 bytes), IDR request (type 19, 1 byte),
    // ACK (type 16, 5 bytes), and click (type 32, 9 bytes) must all open cleanly.
    let capability = Data([18, 0x07])
    let idr = Data([19])
    let ack = Data([16]) + UInt32(42).guestBytes
    let click = Data([32]) + UInt32(42).guestBytes + Data([0x80, 0x00, 0x40, 0x00])

    #expect(try host.open(viewer.seal(capability)) == capability)
    #expect(try host.open(viewer.seal(idr)) == idr)
    #expect(try host.open(viewer.seal(ack)) == ack)
    #expect(try host.open(viewer.seal(click)) == click)

    // Oversized viewer record (> 9 bytes plaintext / > 25 bytes ciphertext+tag) is rejected.
    let oversized = try viewer.seal(Data(repeating: 1, count: 10))
    #expect(throws: GuestLink.Failure.invalid) { try host.open(oversized) }
}

@Test func browserWindowGeometryCapsAndRoundsToEven() throws {
    let samples: [(CGSize, Double)] = [
        (CGSize(width: 1501, height: 999), 2.0),
        (CGSize(width: 3000, height: 2000), 2.0),
        (CGSize(width: 2047.5, height: 1023.5), 1.0),
        (CGSize(width: 320, height: 241), 1.5),
    ]
    for (size, scale) in samples {
        let info = try WindowGeometry.stream(size: size, scale: scale, refresh: 60, maxEdge: 2048)
        #expect(info.pixelWidth <= 2048)
        #expect(info.pixelHeight <= 2048)
        #expect(info.pixelWidth >= 2 && info.pixelWidth % 2 == 0)
        #expect(info.pixelHeight >= 2 && info.pixelHeight % 2 == 0)
    }
}

@Test func syntheticWindowTargetVisibilityFlipsOnStop() async throws {
    let session = SyntheticWindowSession(apps: SyntheticApps(), picture: nil)
    let list = try await session.list()
    let first = try #require(list.windows.first)
    let target = try await session.resolve(first.id, resize: nil) { _ in }
    // Verify nonisolated synchronous visibility check without hopping to MainActor.
    let beforeStop = await Task.detached { target.stillVisible() }.value
    #expect(beforeStop)
    await session.stop()
    let afterStop = await Task.detached { target.stillVisible() }.value
    #expect(!afterStop)
}
