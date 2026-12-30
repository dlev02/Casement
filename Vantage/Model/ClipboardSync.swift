import CryptoKit
import Foundation
import VantageCore

/// A reconnect replays that computer's clipboard. Keep only fingerprints, scoped to the
/// saved computer, so switching computers can't erase or inherit a pending send.
nonisolated struct ClipboardHistory {
    private let defaults: UserDefaults
    private let received: String
    private let sent: String

    init(_ computer: UUID, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        received = "vantage.clipboard.lastReceived.\(computer)"
        sent = "vantage.clipboard.lastSent.\(computer)"
    }

    func noteSent(_ payload: ClipboardPayload) {
        defaults.set(Self.fingerprint(of: payload), forKey: sent)
    }

    func shouldApply(_ payload: ClipboardPayload) -> Bool {
        let copy = Self.fingerprint(of: payload)
        // The old global value has no computer ID. Honor it once on upgrade.
        let legacy = "vantage.clipboard.lastReceived"
        let previous = defaults.string(forKey: received) ?? defaults.string(forKey: legacy)
        if defaults.object(forKey: legacy) != nil { defaults.removeObject(forKey: legacy) }
        defaults.set(copy, forKey: received)
        let echo = copy == defaults.string(forKey: sent)
        // A dropped send can leave the previous copy on the host. Suppress both until
        // the host confirms the send or supplies a different copy.
        if echo || copy != previous { defaults.removeObject(forKey: sent) }
        return copy != previous && !echo
    }

    func clear() {
        defaults.removeObject(forKey: received)
        defaults.removeObject(forKey: sent)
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

#if canImport(UIKit)
import CoreTransferable
import UIKit
import UniformTypeIdentifiers
import os

/// Bridges `UIPasteboard` and the wire clipboard payload. Reading is only done on explicit
/// user action (Send Clipboard); writing is silent.
@MainActor
enum ClipboardSync {
    private static let log = Log(.clipboard)
    /// The pasteboard's change count after the last write from the computer or read for sending.
    private static var lastChangeCount = -1

    /// The computer's clipboard arrived. Written for this device only (`localOnly`), so Universal
    /// Clipboard doesn't carry it on to the person's Mac as a copy that comes back later. The same
    /// payload again (the host sends its clipboard as every session starts, after every reconnect)
    /// is skipped: the pasteboard already holds it, or something the person copied here since,
    /// which it must not overwrite.
    static func apply(_ payload: ClipboardPayload, from computer: UUID) {
        guard !payload.isEmpty else { return }
        let board = UIPasteboard.general
        guard ClipboardHistory(computer).shouldApply(payload) else {
            log.info("from the computer: \(payload.summary, privacy: .public), the same as last time; kept what's here")
            return
        }
        var item: [String: Any] = [:]
        if let text = payload.text { item[UTType.utf8PlainText.identifier] = text }
        if let rtf = payload.rtf { item[UTType.rtf.identifier] = rtf }
        if let png = payload.imagePNG { item[UTType.png.identifier] = png }
        board.setItems([item], options: [.localOnly: true])
        lastChangeCount = board.changeCount
        log.info("from the computer: \(payload.summary, privacy: .public)")
    }

    /// Reads the clipboard for sending to the computer. Call only from a user-initiated action.
    static func currentPayload() -> ClipboardPayload { payloadForSending().payload }

    /// Snapshot of the pasteboard read synchronously on `@MainActor` (so iOS's paste prompt timing
    /// stays accurate), ready to finish heavy PNG encoding and wire-size fitting off `@MainActor`.
    nonisolated struct PreparedSend: @unchecked Sendable {
        let basePayload: ClipboardPayload
        let imageToEncode: UIImage?
        let imageTooLarge: Bool
        let hasStrings: Bool
        let hasImages: Bool
        let waited: Duration
        let immediateProblem: ClipboardProblem?

        /// True when finishing requires PNG encoding or fitting a large image payload.
        var needsBackgroundWork: Bool {
            imageToEncode != nil || (basePayload.imagePNG?.count ?? 0) > 256_000
        }

        func finish() -> (payload: ClipboardPayload, problem: ClipboardProblem?) {
            if let immediateProblem {
                return (ClipboardPayload(), immediateProblem)
            }
            var payload = basePayload
            if let imageToEncode {
                payload.imagePNG = imageToEncode.pngData()
            }
            if payload.isEmpty {
                // It said it had something and gave nothing. Declined only when the read waited on
                // iOS's prompt long enough for a person to answer it; a read that came straight back
                // empty never asked (Paste from Other Apps set to Deny, or the read failed), and
                // telling a new user they refused something they were never asked was wrong.
                let problem: ClipboardProblem = imageTooLarge ? .tooLarge
                    : !(hasStrings || hasImages) ? .unsupported
                    : waited > ClipboardOffer.promptedReadTime ? .notAllowed : .unreadable
                return (payload, problem)
            }
            let (fitted, trimmed) = payload.fittingTheWire()
            if fitted.isEmpty { return (fitted, .tooLarge) }
            return (fitted, imageTooLarge || trimmed.contains(.image) ? .imageLeftOut : nil)
        }
    }

    /// Reads the pasteboard synchronously on `@MainActor` without converting photos to PNG yet, so
    /// callers can run `PreparedSend.finish()` off `@MainActor` when large image work is needed.
    static func preparePayloadForSending() -> PreparedSend {
        let board = UIPasteboard.general
        let hasImages = board.hasImages, hasStrings = board.hasStrings, hasURLs = board.hasURLs
        lastChangeCount = board.changeCount
        guard hasImages || hasStrings || hasURLs else {
            let problem: ClipboardProblem = board.numberOfItems > 0 ? .unsupported : .empty
            log.info("send: nothing to send (\(problem == .empty ? "empty" : "a kind Casement doesn't send", privacy: .public))")
            return PreparedSend(basePayload: ClipboardPayload(), imageToEncode: nil, imageTooLarge: false,
                                hasStrings: false, hasImages: false, waited: .zero, immediateProblem: problem)
        }
        var payload = ClipboardPayload()
        var imageToEncode: UIImage?
        var imageTooLarge = false
        let started = ContinuousClock.now
        if hasImages {
            if let png = board.data(forPasteboardType: UTType.png.identifier) {
                payload.imagePNG = png
            } else if let image = board.image {
                // A photo is converted to PNG; one far beyond what a message carries isn't tried.
                let pixels = image.size.width * image.scale * image.size.height * image.scale
                if pixels <= Self.maxImagePixels { imageToEncode = image } else { imageTooLarge = true }
            }
        }
        if hasStrings {
            payload.rtf = board.data(forPasteboardType: UTType.rtf.identifier)
            payload.text = board.string
        } else if hasURLs, let url = board.url, !url.isFileURL {
            payload.text = url.absoluteString
        }
        let waited = ContinuousClock.now - started
        return PreparedSend(basePayload: payload, imageToEncode: imageToEncode, imageTooLarge: imageTooLarge,
                            hasStrings: hasStrings, hasImages: hasImages, waited: waited, immediateProblem: nil)
    }

    /// Logs the finished result of `preparePayloadForSending()`.
    static func logSendResult(_ result: (payload: ClipboardPayload, problem: ClipboardProblem?), waited: Duration) {
        if result.payload.isEmpty, let problem = result.problem {
            let ms = Int(waited.components.seconds * 1000 + waited.components.attoseconds / 1_000_000_000_000_000)
            log.info("send: read nothing after \(ms) ms (\(String(describing: problem), privacy: .public))")
        } else if !result.payload.isEmpty {
            log.info("send: \(result.payload.summary, privacy: .public)\(result.problem == .imageLeftOut ? " (left out what didn't fit)" : "", privacy: .public)")
        }
    }

    /// The clipboard for sending, made to fit one message, and why it isn't what the person
    /// expects, if it isn't. Only the kinds the pasteboard says it holds are read (asking which
    /// kinds it holds never shows the paste prompt; each read may).
    static func payloadForSending() -> (payload: ClipboardPayload, problem: ClipboardProblem?) {
        let prepared = preparePayloadForSending()
        let result = prepared.finish()
        if prepared.immediateProblem == nil {
            logSendResult(result, waited: prepared.waited)
        }
        return result
    }

    /// Bigger than this (about 40 MP) a picture isn't converted at all: its PNG wouldn't fit.
    nonisolated static let maxImagePixels: CGFloat = 40_000_000

    /// The pasteboard's change count as of Casement's own last read or write.
    static var ownChangeCount: Int { lastChangeCount }
}

#if os(iOS)
/// A copy supplied directly by the system Paste button. Use that one item only, without
/// another read of the general pasteboard or a change to the person's paste permission.
nonisolated struct SystemClipboardItem: Transferable {
    let payload: ClipboardPayload

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(importedContentType: .png) { bytes in
            Self(payload: ClipboardPayload(imagePNG: bytes))
        }
        DataRepresentation(importedContentType: .image) { bytes in
            guard let image = UIImage(data: bytes),
                  image.size.width * image.size.height * image.scale * image.scale <= ClipboardSync.maxImagePixels,
                  let png = image.pngData() else { throw CocoaError(.fileReadCorruptFile) }
            return Self(payload: ClipboardPayload(imagePNG: png))
        }
        DataRepresentation(importedContentType: .rtf) { bytes in
            let text = try NSAttributedString(data: bytes, options: [.documentType: NSAttributedString.DocumentType.rtf],
                                              documentAttributes: nil).string
            return Self(payload: ClipboardPayload(text: text, rtf: bytes))
        }
        ProxyRepresentation(importing: { (url: URL) in
            guard !url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
            return Self(payload: ClipboardPayload(text: url.absoluteString))
        })
        ProxyRepresentation(importing: { (text: String) in Self(payload: ClipboardPayload(text: text)) })
    }
}
#endif

/// "Offer to Send What I Copy": something copied in another app while Casement was away is
/// offered once the session is back on screen. Only the change count and the kinds the pasteboard
/// says it holds are read, which iOS allows without asking; the content is read only when the
/// person taps the offer. A copy is offered once, however often the app comes and goes.
@MainActor
struct ClipboardOffer {
    /// Settings → Connection → Offer to Send What I Copy (`vantage.offerClipboard`, on by default).
    static let settingKey = "vantage.offerClipboard"
    /// Set once the one-time note about Paste from Other Apps has shown.
    static let noteShownKey = "vantage.clipboard.pasteNoteShown"
    /// A read of another app's copy that took this long waited on iOS's paste prompt.
    nonisolated static let promptedReadTime: Duration = .milliseconds(350)
    /// Coming back later than this after the session went live doesn't offer any more.
    static let lateness: Duration = .seconds(15)

    private var leftAt: Int?
    private var offered: Int?
    private var cameBackAt: ContinuousClock.Instant?

    /// The app is going to the background.
    mutating func leaving() {
        leftAt = UIPasteboard.general.changeCount
        cameBackAt = nil
    }

    /// The app is in front again.
    mutating func cameBack(at now: ContinuousClock.Instant) {
        guard leftAt != nil else { return }
        cameBackAt = now
    }

    /// Casement read the clipboard itself (Send Clipboard): that copy needs no offer.
    mutating func noteRead() {
        offered = UIPasteboard.general.changeCount
    }

    /// The pasteboard's change count now (Select Text notes it as it opens).
    static var changeCount: Int { UIPasteboard.general.changeCount }

    /// What to offer for a copy made inside Casement since `count` (Select Text's Copy), if there
    /// is one; it counts as offered, so coming back from another app doesn't offer it again.
    mutating func takeCopyMadeHere(since count: Int) -> ClipboardOfferKind? {
        let board = UIPasteboard.general
        let now = board.changeCount
        guard now != count, now != offered, now != ClipboardSync.ownChangeCount else { return nil }
        offered = now
        if board.hasImages { return .picture }
        if board.hasURLs { return .link }
        if board.hasStrings { return .text }
        return nil
    }

    /// What to offer now, if a copy made while away hasn't been offered yet; taken once.
    mutating func takeOffer(at now: ContinuousClock.Instant) -> ClipboardOfferKind? {
        guard let leftAt, let cameBackAt, now - cameBackAt <= Self.lateness else { return nil }
        let board = UIPasteboard.general
        let count = board.changeCount
        self.leftAt = nil
        self.cameBackAt = nil
        guard count != leftAt, count != offered, count != ClipboardSync.ownChangeCount else { return nil }
        offered = count
        if board.hasImages { return .picture }
        if board.hasURLs { return .link }
        if board.hasStrings { return .text }
        return nil
    }
}
#elseif os(macOS)
import AppKit
import os

/// Bridges the Mac's general pasteboard and the wire clipboard payload (same calls as on iOS).
///
/// Reading is only done on explicit user action: macOS 15.4+ asks before an app reads the
/// general pasteboard programmatically, except for access that is user-originated and paste
/// related (⌘V, a Send Clipboard click). Writing never asks.
@MainActor
enum ClipboardSync {
    static let general = PasteboardSync(pasteboard: .general)

    static func apply(_ payload: ClipboardPayload) { general.apply(payload) }

    /// Reads the clipboard for sending to the Mac. Call only from a user-initiated action.
    static func currentPayload() -> ClipboardPayload { general.currentPayload() }

    /// Snapshot of the Mac pasteboard read synchronously on `@MainActor`, ready to convert TIFF to
    /// PNG and fit the wire off `@MainActor`.
    nonisolated struct PreparedSend: Sendable {
        let basePayload: ClipboardPayload
        let tiffToEncode: Data?
        let pasteboardIsEmpty: Bool
        let changeCount: Int
        let isChanged: Bool

        var needsBackgroundWork: Bool {
            tiffToEncode != nil || (basePayload.imagePNG?.count ?? 0) > 256_000
        }

        func finish() -> (raw: ClipboardPayload, payload: ClipboardPayload, problem: ClipboardProblem?) {
            var payload = basePayload
            if let tiffToEncode,
               let png = NSBitmapImageRep(data: tiffToEncode)?.representation(using: .png, properties: [:]),
               png.count <= PasteboardSync.maxImageBytes {
                payload.imagePNG = png
            }
            guard !payload.isEmpty else {
                return (payload, payload, pasteboardIsEmpty ? .empty : .unsupported)
            }
            let (fitted, trimmed) = payload.fittingTheWire()
            if fitted.isEmpty { return (payload, fitted, .tooLarge) }
            return (payload, fitted, trimmed.contains(.image) ? .imageLeftOut : nil)
        }
    }

    /// Reads the pasteboard synchronously without running TIFF→PNG conversion on `@MainActor`.
    static func preparePayloadForSending() -> PreparedSend { general.prepareCurrentPayload() }

    /// Records the finished payload on `general` so same-Mac echoes aren't re-applied or re-sent.
    /// Returns false when the pasteboard has changed since `changeCount`.
    @discardableResult
    static func recordSent(_ raw: ClipboardPayload, changeCount: Int) -> Bool {
        general.recordSent(raw, changeCount: changeCount)
    }

    /// The clipboard for Send Clipboard, made to fit one message, and why it isn't what the
    /// person expects, if it isn't.
    static func payloadForSending() -> (payload: ClipboardPayload, problem: ClipboardProblem?) {
        let prepared = preparePayloadForSending()
        let finished = prepared.finish()
        recordSent(finished.raw, changeCount: prepared.changeCount)
        return (finished.payload, finished.problem)
    }

    /// For ⌘V paste-through: the clipboard, only if it changed since it was last sent or written
    /// here, else nil. Call only from the paste itself.
    static func changedPayload() -> ClipboardPayload? { general.changedPayload() }

    /// For ⌘V paste-through: prepares any changed clipboard without blocking `@MainActor` on TIFF→PNG.
    static func prepareChangedPayload() -> PreparedSend? { general.prepareChangedPayload() }

    /// Called only for a paste chord in an active Mac window session. A Finder copy should
    /// transfer the files rather than sending the filenames as plain text.
    static func windowPaste() -> (files: [URL], payload: ClipboardPayload?) {
        let prepared = prepareWindowPaste()
        if !prepared.files.isEmpty { return (prepared.files, nil) }
        guard let send = prepared.send else { return ([], nil) }
        let finished = send.finish()
        recordSent(finished.raw, changeCount: send.changeCount)
        return ([], finished.payload)
    }

    /// Reads a window-session paste synchronously without blocking `@MainActor` on TIFF→PNG.
    static func prepareWindowPaste() -> (files: [URL], send: PreparedSend?) {
        let board = general.pasteboard
        guard !general.isPrivate else { return ([], nil) }
        if board.types?.contains(.fileURL) == true {
            let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
            return (urls?.filter(\.isFileURL) ?? [], nil)
        }
        // The person may have copied this from a different window on a different Mac.
        // Comparing against a process-wide last payload would paste that Mac's old clipboard.
        return ([], preparePayloadForSending())
    }
}

/// One pasteboard's side of clipboard sync, injectable for tests (`NSPasteboard(name:)`).
///
/// When the client and the host run on the same Mac they share one pasteboard: the host polls
/// it and sends every change to the client, which writes it back, which the host sees as a new
/// change. So a payload equal to the last one that crossed the wire is never written again while
/// the pasteboard still holds it, and never sent again.
@MainActor
final class PasteboardSync {
    /// Images larger than this aren't sent (bytes of PNG), matching the host.
    nonisolated static let maxImageBytes = 24 * 1024 * 1024

    let pasteboard: NSPasteboard
    private let log = Log(.clipboard)
    /// The last payload applied here or read for sending.
    private(set) var lastSynced: ClipboardPayload?
    /// The pasteboard's change count right after that write or read.
    private var lastChangeCount: Int

    init(pasteboard: NSPasteboard) {
        self.pasteboard = pasteboard
        lastChangeCount = pasteboard.changeCount
    }

    /// Writes a payload from the Mac. Skipped when it's what the pasteboard already holds from
    /// the last sync (the same-Mac echo); written again if anything else was copied since.
    func apply(_ payload: ClipboardPayload) {
        guard !payload.isEmpty else { return }
        if payload == lastSynced, pasteboard.changeCount == lastChangeCount { return }
        let item = NSPasteboardItem()
        if let text = payload.text { item.setString(text, forType: .string) }
        if let rtf = payload.rtf { item.setData(rtf, forType: .rtf) }
        if let png = payload.imagePNG {
            item.setData(png, forType: .png)
            // Many Mac apps paste images only as TIFF.
            if let tiff = NSBitmapImageRep(data: png)?.tiffRepresentation { item.setData(tiff, forType: .tiff) }
        }
        // This Mac only: Universal Clipboard would carry it on to the person's other devices, the
        // computer it came from among them, as a copy that can land late over a newer one.
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        pasteboard.writeObjects([item])
        lastSynced = payload
        lastChangeCount = pasteboard.changeCount
        log.info("from the computer: \(payload.summary, privacy: .public)")
    }

    /// Reads the pasteboard without converting TIFF to PNG yet.
    func prepareCurrentPayload() -> ClipboardSync.PreparedSend {
        let (base, tiff) = readRaw()
        let count = pasteboard.changeCount
        return ClipboardSync.PreparedSend(basePayload: base, tiffToEncode: tiff,
                                          pasteboardIsEmpty: pasteboard.pasteboardItems?.isEmpty ?? true,
                                          changeCount: count, isChanged: true)
    }

    /// Reads the pasteboard if its change count moved, without converting TIFF to PNG yet.
    func prepareChangedPayload() -> ClipboardSync.PreparedSend? {
        guard pasteboard.changeCount != lastChangeCount else { return nil }
        let (base, tiff) = readRaw()
        let count = pasteboard.changeCount
        if tiff == nil, (base.isEmpty || base == lastSynced) {
            lastChangeCount = count
            return nil
        }
        return ClipboardSync.PreparedSend(basePayload: base, tiffToEncode: tiff,
                                          pasteboardIsEmpty: pasteboard.pasteboardItems?.isEmpty ?? true,
                                          changeCount: count, isChanged: true)
    }

    /// Records the finished payload after an async encode, if nothing newer was copied meanwhile.
    /// Returns false when the pasteboard changed since `changeCount`, or when `skipEcho` is true
    /// and `raw` matches `lastSynced` (same-Mac echo).
    @discardableResult
    func recordSent(_ raw: ClipboardPayload, changeCount: Int, skipEcho: Bool = false) -> Bool {
        guard pasteboard.changeCount == changeCount else { return false }
        lastChangeCount = changeCount
        if skipEcho, raw == lastSynced { return false }
        if !raw.isEmpty {
            lastSynced = raw
        }
        return true
    }

    /// Reads the pasteboard and remembers it as sent.
    func currentPayload() -> ClipboardPayload {
        let payload = read()
        lastChangeCount = pasteboard.changeCount
        if !payload.isEmpty { lastSynced = payload }
        return payload
    }

    /// The pasteboard if something new was copied since the last sync (and it isn't what the
    /// Mac sent last), else nil. Checking the change count reads nothing.
    func changedPayload() -> ClipboardPayload? {
        guard pasteboard.changeCount != lastChangeCount else { return nil }
        let payload = read()
        lastChangeCount = pasteboard.changeCount
        guard !payload.isEmpty, payload != lastSynced else { return nil }
        lastSynced = payload
        let fitted = payload.fittingTheWire().payload
        log.info("paste-through: \(fitted.summary, privacy: .public)")
        return fitted.isEmpty ? nil : fitted
    }

    var isPrivate: Bool {
        let types = pasteboard.types ?? []
        return types.contains(.init("org.nspasteboard.ConcealedType")) || types.contains(.init("org.nspasteboard.TransientType"))
    }

    private func readRaw() -> (ClipboardPayload, Data?) {
        guard !isPrivate else { return (ClipboardPayload(), nil) }
        var payload = ClipboardPayload()
        payload.text = pasteboard.string(forType: .string)
        payload.rtf = pasteboard.data(forType: .rtf)
        if let png = pasteboard.data(forType: .png), png.count <= Self.maxImageBytes {
            payload.imagePNG = png
            return (payload, nil)
        }
        return (payload, pasteboard.data(forType: .tiff))
    }

    private func read() -> ClipboardPayload {
        let (base, tiff) = readRaw()
        var payload = base
        if let tiff,
           let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]),
           png.count <= Self.maxImageBytes {
            payload.imagePNG = png
        }
        return payload
    }
}
#endif

/// The note about Paste from Other Apps, with a button to Casement's page in Settings.
enum PasteNote: Equatable {
    /// iOS's paste prompt was declined, so nothing went.
    case declined
    /// The read came back empty without a prompt (Deny, or a failed read).
    case unreadable(ClipboardCommand, revision: UInt64, id: UUID)
    /// It went, after the prompt: once, how to stop iOS asking each time.
    case allowTip
}

/// Why Send Clipboard didn't send what the person expects.
enum ClipboardProblem: Equatable {
    case empty
    /// The pasteboard has something, but reading it gave nothing after iOS's paste prompt: declined.
    case notAllowed
    /// The pasteboard has something, but reading it gave nothing at once, with no prompt: Paste
    /// from Other Apps is set to Deny, or the read failed. Never reported as declined.
    case unreadable
    /// Only kinds Casement doesn't carry (a file).
    case unsupported
    /// Nothing fit in one message.
    case tooLarge
    /// The picture didn't fit; the text went without it.
    case imageLeftOut

    func message(host: HostNoun) -> String {
        switch self {
        case .empty: "The clipboard is empty."
        case .notAllowed: "Casement wasn't allowed to paste. Allow Paste from Other Apps in Casement's settings in the Settings app."
        case .unreadable: "Casement couldn't read what you copied. If Paste from Other Apps is set to Deny for Casement in the Settings app, set it to Ask or Allow."
        case .unsupported: "Send Clipboard sends text and pictures. Use Send Files for files."
        case .tooLarge: "That's too large to send to \(host.the)."
        case .imageLeftOut: "The picture was too large, so only its text went."
        }
    }
}
