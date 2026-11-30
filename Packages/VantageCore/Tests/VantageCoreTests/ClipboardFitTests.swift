import Foundation
import Testing
@testable import VantageCore

/// A clipboard message over the frame limit closes the connection on the receiving side, and the
/// host resends its clipboard when a session starts, so an oversized copy must never be sent.
@Suite struct ClipboardFitTests {
    @Test func anImageTooBigForOneFrameIsLeftOutAndTheTextStillGoes() throws {
        // 24 MB of PNG (the old image cap) is 32 MB of base64: over the 32 MiB frame limit.
        let payload = ClipboardPayload(text: "caption", imagePNG: Data(count: 24 * 1024 * 1024), rtf: Data("{\\rtf1 x}".utf8))
        #expect(try Message.clipboard(payload).encodedPayload().count > Int(Frame.maxPayloadLength))
        let (fitted, trimmed) = payload.fittingTheWire()
        #expect(trimmed == [.image])
        #expect(fitted.text == "caption" && fitted.rtf != nil && fitted.imagePNG == nil)
        #expect(try Message.clipboard(fitted).encodedPayload().count <= ClipboardPayload.maxEncodedBytes)
    }

    @Test func aPayloadThatFitsIsSentAsItIs() {
        let payload = ClipboardPayload(text: "hello\n\"quoted\"", imagePNG: Data(count: 4 * 1024 * 1024))
        let (fitted, trimmed) = payload.fittingTheWire()
        #expect(trimmed.isEmpty && fitted == payload)
    }

    @Test func base64SlashesCountTowardTheLimit() throws {
        // JSONEncoder escapes base64's "/" as "\/": 20 MB of 0xFF bytes is 27 MB of base64 but
        // 53 MB of JSON. Counting base64 at its plain length let this through.
        let payload = ClipboardPayload(text: "caption", imagePNG: Data(repeating: 0xFF, count: 20 * 1024 * 1024))
        let (fitted, trimmed) = payload.fittingTheWire()
        #expect(trimmed == [.image] && fitted.text == "caption")
        #expect(try Message.clipboard(fitted).encodedPayload().count <= ClipboardPayload.maxEncodedBytes)
    }

    @Test func rightAtTheLimitTheEncodedSizeDecides() throws {
        // Escapes make JSON text bigger than its UTF-8; the estimate alone mustn't let it through.
        let text = String(repeating: "\u{1}", count: 2000)
        let payload = ClipboardPayload(text: text)
        let encoded = try Message.clipboard(payload).encodedPayload().count
        #expect(payload.fittingTheWire(limit: encoded).trimmed.isEmpty)
        #expect(payload.fittingTheWire(limit: encoded - 1).trimmed == [.text])
    }
}
