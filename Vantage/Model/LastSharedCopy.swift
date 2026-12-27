import CryptoKit
import Foundation
import VantageCore

/// The last copies this device and the computer had from each other. They turn up here again
/// without being new: the computer sends its clipboard as every session starts, and Universal
/// Clipboard brings a Mac's copies by itself. Only one-way hashes are kept, never the content.
nonisolated struct LastSharedCopy {
    /// What the computer last said it holds. Kept across launches, like the next one.
    static let receivedKey = "vantage.clipboard.lastReceived"
    /// What this device has sent since. A send into a dying connection never arrives, so until the
    /// computer says it holds this one, it may still hold the other.
    static let sentKey = "vantage.clipboard.lastSent"

    private let defaults: UserDefaults
    /// The text the computer's clipboard held when it last said so (a hash, this run only).
    private var computersText: Int?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The computer's clipboard arrived. False when this device had that copy already: it still
    /// holds it, or something copied here since, which it must not replace.
    mutating func takeFromComputer(_ payload: ClipboardPayload) -> Bool {
        computersText = payload.text?.hashValue
        let copy = Self.fingerprint(of: payload)
        guard copy != defaults.string(forKey: Self.receivedKey) else { return false }
        let cameFromHere = copy == defaults.string(forKey: Self.sentKey)
        defaults.set(copy, forKey: Self.receivedKey)
        defaults.removeObject(forKey: Self.sentKey)
        return !cameFromHere
    }

    /// This device's copy went to the computer, which sends it back as the next session starts.
    mutating func noteSent(_ payload: ClipboardPayload) {
        computersText = nil
        defaults.set(Self.fingerprint(of: payload), forKey: Self.sentKey)
    }

    /// The computer's own last text, whatever formats it came back here with.
    func isComputers(_ text: String?) -> Bool {
        guard let text else { return false }
        return text.hashValue == computersText
    }

    private static func fingerprint(of payload: ClipboardPayload) -> String {
        var hash = SHA256()
        for part in [payload.text.map { Data($0.utf8) }, payload.rtf, payload.imagePNG] {
            hash.update(data: Data([part == nil ? 0 : 1]))
            if let part { hash.update(data: part) }
        }
        return Data(hash.finalize()).base64EncodedString()
    }
}
