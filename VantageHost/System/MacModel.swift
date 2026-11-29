import Foundation
import IOKit

/// What this Mac is, in the words About This Mac uses ("MacBook Pro (14-inch, Nov 2023)"), for
/// `AuthResult.hostModel`. Read once, locally: Apple silicon keeps the marketing name in the
/// device tree's `product` node; an Intel Mac has none there, so it gets its family from
/// `hw.model` ("MacBookPro16,1" → "MacBook Pro"). Never a network lookup.
nonisolated enum MacModel {
    static let marketingName: String? = productName() ?? family(of: hardwareModel())

    private static func productName() -> String? {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
        guard entry != 0 else { return nil }
        defer { IOObjectRelease(entry) }
        guard let data = IORegistryEntryCreateCFProperty(entry, "product-name" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Data else { return nil }
        let name = String(decoding: data.prefix { $0 != 0 }, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    private static func hardwareModel() -> String {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &bytes, &size, nil, 0) == 0 else { return "" }
        return String(cString: bytes)
    }

    /// The family an identifier names, longest prefix first ("MacBookPro" before "MacBook").
    static func family(of identifier: String) -> String? {
        let families: [(String, String)] = [
            ("MacBookPro", "MacBook Pro"), ("MacBookAir", "MacBook Air"), ("MacBook", "MacBook"),
            ("Macmini", "Mac mini"), ("MacPro", "Mac Pro"), ("iMacPro", "iMac Pro"), ("iMac", "iMac"),
        ]
        return families.first { identifier.hasPrefix($0.0) }?.1
    }
}
