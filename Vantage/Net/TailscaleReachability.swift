import Foundation
import Network
import VantageCore

/// Detects whether Tailscale is active on this device by inspecting active local interfaces for
/// Tailscale's exclusive IPv6 ULA prefix (`fd7a:115c:a1e0::/48`), distinguishing it from other
/// VPNs that also assign `100.64.0.0/10` addresses. There is no public LocalAPI on iOS, so this
/// is the most reliable signal available to a third-party app.
@MainActor
@Observable
final class TailscaleReachability {
    #if os(visionOS)
    /// Shared across visionOS windows (the list and each session window).
    static let shared = TailscaleReachability()
    #endif

    private(set) var isActive = false
    /// Another VPN tunnel interface is active on this device while Tailscale isn't connected.
    private(set) var otherVPNActive = false
    /// The full classified local Tailscale status.
    private(set) var status: VantageNetwork.LocalTailscaleStatus = .disconnected(otherVPNActive: false)
    /// This device's tailnet IPv4 address, when Tailscale is confirmed up.
    private(set) var address: String?
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "vantage.reachability")
    private let log = Log(.client)
    private var started = false
    private var hasLoggedStatus = false
    private var observers: [any NSObjectProtocol] = []

    func start() {
        guard !started else { return }
        started = true
        let center = NotificationCenter.default
        #if canImport(UIKit)
        #if DEBUG
        if ClientOptions.tailscaleStartsOff {
            pretendsOff = true
            // Leaving the app stands for going to Tailscale and turning it on.
            observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.pretendsOff = false }
            })
        }
        #endif
        for name in [UIApplication.willEnterForegroundNotification, UIApplication.didBecomeActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
        #elseif os(macOS)
        observers.append(center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        })
        #endif
        refresh()
        monitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        monitor.start(queue: queue)
    }

    isolated deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        monitor.cancel()
    }

    #if DEBUG
    /// `-VantageTailscaleOff 1`: off until the app has been left once.
    private var pretendsOff = false
    #endif

    func refresh() {
        let current: VantageNetwork.LocalTailscaleStatus
        #if DEBUG
        if pretendsOff {
            current = .disconnected(otherVPNActive: false)
        } else {
            current = VantageNetwork.localTailscaleStatus()
        }
        #else
        current = VantageNetwork.localTailscaleStatus()
        #endif
        let changed = !hasLoggedStatus || current != status
        status = current
        isActive = current.isConnected
        otherVPNActive = current.otherVPNActive
        let addresses = current.connectedAddresses
        address = addresses.first { !$0.contains(":") } ?? addresses.first
        if changed {
            hasLoggedStatus = true
            switch current {
            case .connected:
                log.info("tailscale reachability: connected")
            case .ambiguousCGNAT(_, let hasOtherVPN):
                log.info("tailscale reachability: ambiguous CGNAT (other VPN: \(hasOtherVPN, privacy: .public))")
            case .disconnected(let otherVPN):
                log.info("tailscale reachability: disconnected (other VPN: \(otherVPN, privacy: .public))")
            }
        }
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
