import Foundation

/// The second pass over anything that leaves this device in a report (and over every line the
/// log file keeps): whatever still looks like an address, a tailnet or Bonjour name, an email, a
/// key, a pairing code or a home folder is replaced, even where a log line forgot to mark it
/// private. IP addresses keep their kind (`<ip:tailscale>`, `<ip:lan>`, `<ip:loopback>`…),
/// which is usually what a report needs to know. `terms` are exact strings to remove as well:
/// the names of this device, the computers it knows and the people using it.
public struct ReportRedactor: @unchecked Sendable { // NSRegularExpression is immutable and thread-safe
    private let terms: NSRegularExpression?

    /// Words too common to remove wherever they appear, even when a computer is named just that.
    static let genericNames: Set<String> = ["mac", "ipad", "iphone", "pc", "windows", "computer", "desktop",
                                            "laptop", "casement", "localhost", "macbook", "imac", "host", "device"]

    public init(terms: [String] = []) {
        let usable = Set(terms.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            .filter { $0.count >= 4 && !Self.genericNames.contains($0.lowercased()) }
            .sorted { $0.count > $1.count }
        if usable.isEmpty {
            self.terms = nil
        } else {
            let pattern = usable.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
            self.terms = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        }
    }

    public func redact(_ text: String) -> String {
        var text = text
        if let terms { text = Self.replace(terms, in: text) { _ in "<name>" } }
        text = Self.replace(Self.tailscaleKey, in: text) { _ in "tskey-<key>" }
        text = Self.replace(Self.email, in: text) { _ in "<email>" }
        text = Self.replace(Self.tailnetName, in: text) { _ in "<tailnet-name>" }
        text = Self.replace(Self.bonjourName, in: text) { _ in "<name>.local" }
        text = Self.replace(Self.ipv6, in: text) { Self.looksLikeIPv6($0) ? "<ip:v6>" : nil }
        text = Self.replace(Self.ipv4, in: text) { Self.ipv4Kind($0).map { "<ip:\($0)>" } }
        text = Self.replace(Self.hexKey, in: text) { _ in "<key>" }
        text = Self.replace(Self.base64Key, in: text) { Self.looksLikeBase64Key($0) ? "<key>" : nil }
        text = Self.replace(Self.homeFolder, in: text) { $0.hasPrefix("/Users/Shared") ? nil : "/Users/<user>" }
        text = Self.replace(Self.pairingCode, in: text, template: "$1<code>")
        return text
    }

    // MARK: Patterns

    private static func regex(_ pattern: String, _ options: NSRegularExpression.Options = []) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: options) // lint:allow (fixed patterns)
    }

    static let tailscaleKey = regex(#"tskey-[A-Za-z0-9-]+"#)
    static let email = regex(#"[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}"#)
    static let tailnetName = regex(#"(?:[A-Za-z0-9-]+\.)*[A-Za-z0-9-]+\.(?:ts\.net|beta\.tailscale\.net)\.?"#, [.caseInsensitive])
    static let bonjourName = regex(#"(?<![\w.-])[A-Za-z0-9][A-Za-z0-9-]*\.local\b\.?"#)
    static let ipv6 = regex(#"(?<![0-9A-Fa-f:.])(?:[0-9A-Fa-f]{0,4}:){2,7}[0-9A-Fa-f]{0,4}(?:%[A-Za-z0-9]+)?(?![0-9A-Fa-f:])"#)
    static let ipv4 = regex(#"(?<![\d.])(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?!\.?\d)"#)
    static let hexKey = regex(#"(?<![0-9A-Fa-f])[0-9A-Fa-f]{32,}(?![0-9A-Fa-f])"#)
    static let base64Key = regex(#"(?<![A-Za-z0-9+/])[A-Za-z0-9+/]{32,}={0,2}"#)
    static let homeFolder = regex(#"/Users/[^/\s:"']+"#)
    static let pairingCode = regex(#"((?:pairing )?code\W{0,3})\d{6}\b"#, [.caseInsensitive])

    /// Colons alone don't make an address: times (02:19:03) and Swift's `Type::member` don't count.
    static func looksLikeIPv6(_ match: String) -> Bool {
        let colons = match.filter { $0 == ":" }.count
        let hexDigits = match.prefix { $0 != "%" }.filter(\.isHexDigit).count
        if match.contains("::") { return hexDigits >= 3 }
        return colons >= 3 && hexDigits >= 4
    }

    static func ipv4Kind(_ match: String) -> String? {
        let octets = match.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else { return nil }
        switch (octets[0], octets[1]) {
        case (127, _): return "loopback"
        case (100, 64...127): return "tailscale"
        case (10, _), (172, 16...31), (192, 168): return "lan"
        case (169, 254): return "link-local"
        case (0, _): return "unspecified"
        default: return "public"
        }
    }

    /// A key has digits and both cases; a long run of letters or a path usually doesn't.
    static func looksLikeBase64Key(_ match: String) -> Bool {
        guard !match.hasPrefix("/"), match.filter({ $0 == "/" }).count < 3 else { return false } // a path
        return match.contains(where: \.isNumber) && match.contains(where: \.isUppercase) && match.contains(where: \.isLowercase)
    }

    private static func replace(_ regex: NSRegularExpression, in text: String,
                                with replacement: (String) -> String?) -> String {
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var result = ""
        var last = 0
        for match in matches {
            let found = ns.substring(with: match.range)
            guard let replaced = replacement(found) else { continue }
            result += ns.substring(with: NSRange(location: last, length: match.range.location - last))
            result += replaced
            last = match.range.location + match.range.length
        }
        result += ns.substring(from: last)
        return result
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, template: String) -> String {
        regex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: template)
    }
}

public extension ReportRedactor {
    /// What kind of address something is, for a log line that mustn't hold the address itself:
    /// "Tailscale address", "LAN address", "loopback address", "tailnet name", "Bonjour service"…
    static func addressKind(_ address: String) -> String {
        let text = address.trimmingCharacters(in: .whitespaces)
        if text.contains("._tcp") { return "Bonjour service" }
        if let match = ipv4.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)),
           let kind = ipv4Kind((text as NSString).substring(with: match.range)) {
            return kind == "lan" ? "LAN address" : kind == "tailscale" ? "Tailscale address" : "\(kind) address"
        }
        let lower = text.lowercased()
        if lower.hasPrefix("fd7a:115c:a1e0") || lower.hasPrefix("[fd7a:115c:a1e0") { return "Tailscale IPv6 address" }
        if lower.hasPrefix("::1") || lower.hasPrefix("[::1]") { return "loopback address" }
        if lower.hasPrefix("fe80") || lower.hasPrefix("[fe80") { return "link-local IPv6 address" }
        if text.filter({ $0 == ":" }).count >= 2 { return "IPv6 address" }
        if lower.contains(".ts.net") { return "tailnet name" }
        if lower.contains(".local") { return "Bonjour name" }
        return "name"
    }
}
