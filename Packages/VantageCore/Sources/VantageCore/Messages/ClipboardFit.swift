import Foundation

extension ClipboardPayload {
    /// The largest clipboard message either side sends: a frame over `Frame.maxPayloadLength` is
    /// refused by the receiver, which closes the connection, and the host sends its clipboard again
    /// as the session starts, so one oversized copy used to drop every reconnect too.
    public static let maxEncodedBytes = Int(Frame.maxPayloadLength) - 64 * 1024

    /// What was left out to fit.
    public struct Trimmed: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let image = Trimmed(rawValue: 1)
        public static let richText = Trimmed(rawValue: 2)
        public static let text = Trimmed(rawValue: 4)
    }

    /// This payload made to fit one frame: the image goes first (base64 makes it a third bigger),
    /// then the rich text, and text only when nothing else is left (so nothing is sent).
    public func fittingTheWire(limit: Int = ClipboardPayload.maxEncodedBytes) -> (payload: ClipboardPayload, trimmed: Trimmed) {
        var payload = self
        var trimmed: Trimmed = []
        func fits(_ payload: ClipboardPayload) -> Bool {
            // A worst-case bound that needs no encoding pass; past it, the encoded size decides.
            // JSONEncoder writes base64's "/" as "\/", so base64 counts twice (an image of 0xFF
            // bytes is all slashes), and a control character escapes to six bytes ("\u0001"), so
            // text counts six times.
            let estimate = 2 * (Self.base64Length(payload.imagePNG) + Self.base64Length(payload.rtf)) + 64
                + 6 * (payload.text.map { $0.utf8.count } ?? 0)
            if estimate < limit { return true }
            return ((try? Message.clipboard(payload).encodedPayload().count) ?? .max) <= limit
        }
        if !fits(payload), payload.imagePNG != nil { payload.imagePNG = nil; trimmed.insert(.image) }
        if !fits(payload), payload.rtf != nil { payload.rtf = nil; trimmed.insert(.richText) }
        if !fits(payload), payload.text != nil { payload.text = nil; trimmed.insert(.text) }
        return (payload, trimmed)
    }

    /// The kinds it carries and their sizes, for logs (never the content).
    public var summary: String {
        var parts: [String] = []
        if let text { parts.append("text \(text.utf8.count) B") }
        if let rtf { parts.append("rich text \(rtf.count) B") }
        if let imagePNG { parts.append("image \(imagePNG.count) B") }
        return parts.isEmpty ? "empty" : parts.joined(separator: ", ")
    }

    private static func base64Length(_ data: Data?) -> Int {
        guard let data else { return 0 }
        return (data.count + 2) / 3 * 4
    }
}
