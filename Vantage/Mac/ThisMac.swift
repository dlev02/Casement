#if os(macOS)
import Foundation
import Network
import SystemConfiguration
import VantageCore

/// Is the Mac a session connects to the one it runs on? Then the pointer and keys it sends come
/// straight back through the host (the host's events are stamped, so they aren't sent again,
/// but the pointer still fights the one moving it), and the picture shows itself.
enum ThisMac {
    /// A loopback or one of this Mac's own tailnet addresses, or the host said this Mac's name.
    static func isHost(address: String, hostName: String?) -> Bool {
        let address = address.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        if ["localhost", "127.0.0.1", "::1"].contains(address) || address.hasPrefix("127.") { return true }
        if VantageNetwork.localTailscaleAddresses().contains(where: { $0.lowercased() == address }) { return true }
        if let hostName, !hostName.isEmpty, let computerName, hostName == computerName { return true }
        return false
    }

    /// This Mac's name in Sharing settings (what Vantage Host reports as its own).
    static let computerName: String? = SCDynamicStoreCopyComputerName(nil, nil) as String?

    /// This Mac's local host name ("Studio-Mac"), which Tailscale lowercases into its
    /// machine name and MagicDNS name.
    static let localHostName: String? = SCDynamicStoreCopyLocalHostName(nil) as String?

    /// Is this saved computer the Mac Casement runs on? iCloud brings it here from the iPhone or
    /// iPad that added it, and connecting to it would only show this Mac to itself, so the device
    /// list leaves it out while the entry itself stays saved (and syncing) for the other devices.
    /// Matches one of this Mac's tailnet addresses, its MagicDNS name, or its name; never
    /// loopback, which only a test or a debug launch saves (`-VantageSeedHost 127.0.0.1:…`), and
    /// never while `-VantageAllowSelfControl 1` asks for this Mac on purpose.
    static func isSavedDevice(_ device: SavedDevice) -> Bool {
        matcher.matches(device)
    }

    /// Saved computers other than this Mac, in their order.
    static func others(in devices: [SavedDevice]) -> [SavedDevice] {
        let matcher = matcher
        return devices.filter { !matcher.matches($0) }
    }

    /// This Mac's addresses and names, read again at most every few seconds: the device list
    /// asks on every redraw, and Tailscale's addresses only change when it connects.
    private static var matcher: Matcher {
        if let cached = cachedMatcher, cached.read.timeIntervalSinceNow > -5 { return cached.matcher }
        let matcher = Matcher()
        cachedMatcher = (matcher, Date())
        return matcher
    }
    private static var cachedMatcher: (matcher: Matcher, read: Date)?

    /// One look at this Mac's addresses and names, for checking a whole list.
    private struct Matcher {
        private let addresses: Set<String>
        private let names: Set<String>

        init() {
            addresses = MacSessionOptions.allowSelfControl
                ? [] : Set(VantageNetwork.localTailscaleAddresses().map { $0.lowercased() })
            names = MacSessionOptions.allowSelfControl
                ? [] : Set([ThisMac.computerName, ThisMac.localHostName].compactMap { $0?.lowercased() }.filter { !$0.isEmpty })
        }

        func matches(_ device: SavedDevice) -> Bool {
            if addresses.isEmpty && names.isEmpty { return false }
            for address in [device.host, device.privateAddress].compactMap({ $0 }) {
                let host = Self.hostPart(of: address)
                if host.isEmpty || Self.isLoopback(host) { continue }
                if addresses.contains(host) { return true }
                // A MagicDNS name ("studio-mac.tail1234.ts.net") or a short one: its
                // first label is the machine name Tailscale made from the local host name.
                if IPv4Address(host) == nil, IPv6Address(host) == nil,
                   let label = host.split(separator: ".").first, names.contains(String(label)) {
                    return true
                }
            }
            return names.contains(device.name.lowercased())
        }

        /// The address without brackets or a `:port`, lowercased.
        private static func hostPart(of address: String) -> String {
            var text = address.trimmingCharacters(in: .whitespaces).lowercased()
            if text.hasPrefix("["), let close = text.firstIndex(of: "]") {
                return String(text[text.index(after: text.startIndex)..<close])
            }
            // One colon is a host and port; more is a bare IPv6 address.
            if text.filter({ $0 == ":" }).count == 1, let colon = text.firstIndex(of: ":") {
                text = String(text[..<colon])
            }
            return text
        }

        private static func isLoopback(_ host: String) -> Bool {
            host == "localhost" || host == "::1" || host.hasPrefix("127.")
        }
    }
}

/// Launch arguments for the Mac client's session (DEBUG only).
enum MacSessionOptions {
    /// `-VantageAllowSelfControl 1`: a session with this same Mac starts with input on anyway.
    static var allowSelfControl: Bool { flag("-VantageAllowSelfControl") }
    /// `-VantageKeyProbe 1`: the keys sent, as `session.keyProbe`'s value.
    static var keyProbe: Bool { flag("-VantageKeyProbe") }

    private static func flag(_ name: String) -> Bool {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return false }
        return arguments[index + 1] == "1"
        #else
        false
        #endif
    }
}
#endif
