import Foundation
import Network
import VantageCore

/// Detects whether Tailscale appears to be active on this device by looking for a local interface
/// address inside Tailscale's CGNAT range. There is no public LocalAPI on iOS, so this is the
/// most reliable signal available to a third-party app.
@MainActor
@Observable
final class TailscaleReachability {
    private(set) var isActive = false
    /// This device's tailnet IPv4 address, when Tailscale is up.
    private(set) var address: String?
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "vantage.reachability")

    func start() {
        #if DEBUG && canImport(UIKit)
        if ClientOptions.tailscaleStartsOff {
            pretendsOff = true
            // Leaving the app stands for going to Tailscale and turning it on.
            NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.pretendsOff = false }
            }
        }
        #endif
        refresh()
        monitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        monitor.start(queue: queue)
    }

    #if DEBUG
    /// `-VantageTailscaleOff 1`: off until the app has been left once.
    private var pretendsOff = false
    #endif

    func refresh() {
        var addresses = VantageNetwork.localTailscaleAddresses()
        #if DEBUG
        if pretendsOff { addresses = [] }
        #endif
        isActive = !addresses.isEmpty
        address = addresses.first { !$0.contains(":") } ?? addresses.first
    }

    /// Tailscale for Mac: the standalone download (System Extension) or the App Store build.
    static let macTailscaleBundleIDs = ["io.tailscale.ipn.macsys", "io.tailscale.ipn.macos"]

    /// Tailscale on the App Store, for when the app isn't installed.
    static let appStoreURL = URL(string: "https://apps.apple.com/app/id1470499037")!

    /// The Tailscale app is installed on this device, so Open rather than Get. iOS answers only for
    /// schemes listed in `LSApplicationQueriesSchemes` (Info.plist has `tailscale`).
    static var isAppInstalled: Bool {
        #if canImport(UIKit)
        URL(string: "tailscale://").map { UIApplication.shared.canOpenURL($0) } ?? false
        #elseif os(macOS)
        macTailscaleBundleIDs.contains { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }
        #else
        false
        #endif
    }

    static func openTailscaleApp() {
        #if canImport(UIKit)
        if let url = URL(string: "tailscale://") {
            Task { @MainActor in
                // `open` reports false when nothing handles tailscale://, i.e. Tailscale isn't installed.
                if await !UIApplication.shared.open(url) {
                    await UIApplication.shared.open(appStoreURL)
                }
            }
        }
        #elseif os(macOS)
        let workspace = NSWorkspace.shared
        if let app = macTailscaleBundleIDs.lazy.compactMap(workspace.urlForApplication(withBundleIdentifier:)).first {
            workspace.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
        } else if let download = URL(string: "https://tailscale.com/download/mac") {
            workspace.open(download)
        }
        #endif
    }
}

#if canImport(UIKit)
import UIKit
#elseif os(macOS)
import AppKit
#endif
