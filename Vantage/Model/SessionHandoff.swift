import Foundation
import VantageCore

/// Another device took the computer's screen over (`DisconnectMessage.movedToName`): the device
/// it went to, as that device names itself, and how to show it. The session that was showing the
/// screen stops there and doesn't reconnect by itself (`ClientSession.State.handedOff`), so two
/// devices never take it back and forth; Use Here takes it back on purpose.
nonisolated struct SessionHandoff: Equatable, Sendable {
    /// What the device calls itself ("Alex's iPad", or just "iPad", which is all iOS gives an app).
    let name: String
    /// Its hardware model ("iPad16,6", "Mac16,1", "RealityDevice14,1"), when the host said.
    let model: String?

    init(name: String, model: String?) {
        self.name = name
        self.model = model
    }

    /// The handoff a host's goodbye describes; nil for any other goodbye.
    init?(_ goodbye: DisconnectMessage) {
        guard let name = goodbye.movedToName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        self.init(name: name, model: goodbye.movedToModel)
    }

    enum Kind: Equatable, Sendable {
        case iPad, iPhone, mac, visionPro, other
    }

    /// Read from the model first; a model that says nothing (a simulator from before models were
    /// sent said "arm64") leaves it to the name.
    var kind: Kind {
        if let model {
            if model.hasPrefix("iPad") { return .iPad }
            if model.hasPrefix("iPhone") { return .iPhone }
            if model.hasPrefix("RealityDevice") { return .visionPro }
            if model.hasPrefix("Mac") || model.hasPrefix("iMac") { return .mac }
        }
        for (word, kind) in [("iPad", Kind.iPad), ("iPhone", .iPhone), ("Vision", .visionPro), ("Mac", .mac)]
        where name.localizedStandardContains(word) {
            return kind
        }
        return .other
    }

    /// The device's symbol for the card.
    var symbol: String {
        switch kind {
        case .iPad: "ipad.landscape"
        case .iPhone: "iphone"
        case .visionPro: "visionpro"
        case .mac:
            ["iMac", "Mac mini", "Mac Studio", "Mac Pro"].contains { name.localizedStandardContains($0) } ? "desktopcomputer" : "laptopcomputer"
        case .other: "display"
        }
    }

    /// "Alex's iPad", or "your iPad" when the name is only what kind of device it is.
    var deviceName: String {
        let noun: String? = switch kind {
        case .iPad: "iPad"
        case .iPhone: "iPhone"
        case .mac: "Mac"
        case .visionPro: "Apple Vision Pro"
        case .other: nil
        }
        if let noun, Self.isOnlyAKind(name) { return "your \(noun)" }
        return name
    }

    /// "iPad", "iPhone Pro", "Mac", "Apple Vision Pro": a name that says nothing about whose it is.
    private static func isOnlyAKind(_ name: String) -> Bool {
        let generic = ["iPad", "iPad Pro", "iPad Air", "iPad mini", "iPhone", "iPhone Pro", "iPhone Air", "Mac", "MacBook",
                       "MacBook Air", "MacBook Pro", "iMac", "Mac mini", "Mac Studio", "Mac Pro", "Apple Vision Pro", "Vision Pro"]
        return generic.contains { $0.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
    }
}
