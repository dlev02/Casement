import Foundation
import Network
import Observation
import VantageCore
import os

/// Info → Check Connection: tries each way this device could reach a computer right now and says
/// how each went, with the time the connection took to open (one round trip).
///
/// - the local network, when Settings → Local Network is on and the computer is advertising
///   there under the key this device paired with;
/// - its private address (its own VPN or home network), when one is saved;
/// - its saved address over Tailscale: the signed availability check (`HostAvailabilityProbe`),
///   which proves Casement Host holds the computer's key;
/// - on a Mac, Screen Sharing's port (5900, what Log In uses) at that address and at the home
///   network address if one is saved.
///
/// Only the computer's own addresses are contacted: nothing new leaves the device.
@MainActor @Observable
final class ConnectionCheck {
    nonisolated enum Outcome: Equatable, Sendable {
        case checking
        case passed(Duration?)
        /// Reached, but with something to say (pair first, update, permissions).
        case warning(String, Duration?)
        case failed(String)
    }

    nonisolated struct Step: Identifiable, Equatable, Sendable {
        enum Kind: Hashable, Sendable { case localNetwork, privateAddress, tailscale, savedAddress, screenSharing, screenSharingHome }
        let kind: Kind
        var outcome: Outcome = .checking
        /// The address the step tried, when it's worth showing (the private address).
        var detail: String?
        /// DEBUG: "This Mac" for a test host on loopback (`ConnectionHistory.Route.testHostName`).
        var testHostName: String?
        var id: Kind { kind }

        var title: String {
            if let testHostName { return testHostName }
            return switch kind {
            case .localNetwork: ConnectionHistory.Route.localNetwork.name
            case .privateAddress: ConnectionHistory.Route.privateAddress.name
            case .tailscale: ConnectionHistory.Route.tailscale.name
            // A saved address outside Tailscale is a private address too.
            case .savedAddress: ConnectionHistory.Route.privateAddress.name
            case .screenSharing: "Screen Sharing"
            case .screenSharingHome: "Screen Sharing at Home"
            }
        }
    }

    private(set) var steps: [Step] = []
    /// One plain sentence once every step is in.
    private(set) var summary: String?
    private(set) var isRunning = false
    /// Tailscale isn't up on this device, as the check started.
    private(set) var tailscaleIsOff = false
    /// Another VPN tunnel interface was active on this device while Tailscale was off.
    private(set) var otherVPNActive = false
    /// The network this device was on for the check ("Wi-Fi", "cellular"), so a second check on
    /// another network can be told apart; nil until one runs.
    private(set) var network: String?
    private let log = Log(.session)

    nonisolated static let screenSharingPort: UInt16 = 5900

    func run(_ device: SavedDevice, tailscaleActive: Bool, otherVPNActive: Bool = false) async {
        guard !isRunning else { return }
        isRunning = true
        defer { isRunning = false }
        summary = nil
        tailscaleIsOff = !tailscaleActive
        self.otherVPNActive = !tailscaleActive && otherVPNActive
        let host = HostNoun(device.platform)

        guard let address = try? ConnectionAddress(host: device.host, port: String(device.port)),
              let port = NWEndpoint.Port(rawValue: address.port) else {
            steps = []
            summary = "The saved address isn't valid. Correct it in Edit."
            return
        }
        let identity = (try? KeychainStore(service: "com.benjaminlevinson.vantage.client").loadOrCreateIdentity()) ?? DeviceIdentity()
        var saved = device
        saved.host = address.host
        let routes = HostRoute.candidates(for: saved, port: port, tailscaleActive: true)
        let localRoute = routes.first { $0.kind == .bonjour }
        let savedRoute = routes[routes.count - 1]
        // The private address is checked even before pairing, which the row then asks for.
        let privateAddress = device.privateEndpoint
        let privateRoute = privateAddress.flatMap(HostRoute.privateRoute)
        let home = device.platform == .windows ? nil : ScreenSharingPassword.homeAddress(of: device)
        network = await Self.currentNetwork()

        var plan: [Step] = []
        if localRoute != nil { plan.append(Step(kind: .localNetwork)) }
        if let privateAddress {
            plan.append(Step(kind: .privateAddress,
                             detail: privateAddress.port == device.port ? privateAddress.host : device.privateAddress))
        }
        // `-VantageDemoRoutes 1` checks a loopback test host as the Tailscale computer it stands for.
        let savedKind: Step.Kind = savedRoute.looksPrivate && !ClientOptions.isDemoLoopback(address.host) ? .savedAddress : .tailscale
        // `-VantageLogInFixture 1`: Screen Sharing answers everywhere, so port 5900 isn't tried.
        let screenSharingAnswers = ClientOptions.logInFixture
        plan.append(Step(kind: savedKind,
                         testHostName: ConnectionHistory.Route.testHostName(device.host)))
        if device.platform != .windows {
            plan.append(Step(kind: .screenSharing))
            if home != nil { plan.append(Step(kind: .screenSharingHome)) }
        }
        steps = plan
        let started = ContinuousClock.now

        var results: [Step.Kind: Outcome] = [:]
        await withTaskGroup(of: (Step.Kind, Outcome).self) { group in
            if let localRoute {
                group.addTask {
                    let result = await HostAvailabilityProbe.probe(localRoute, device: device, identity: identity, timeout: localRoute.connectTimeout)
                    return (.localNetwork, Self.outcome(result.availability, time: result.connectTime, host: host))
                }
            }
            if let privateRoute {
                group.addTask {
                    let result = await HostAvailabilityProbe.probe(privateRoute, device: device, identity: identity, timeout: .seconds(5))
                    return (.privateAddress, Self.outcome(result.availability, time: result.connectTime, host: host))
                }
            }
            group.addTask {
                let result = await HostAvailabilityProbe.probe(savedRoute, device: device, identity: identity, timeout: .seconds(6))
                return (savedKind, Self.outcome(result.availability, time: result.connectTime, host: host))
            }
            if device.platform != .windows {
                let tailnetHost = address.host
                group.addTask {
                    if screenSharingAnswers { return (.screenSharing, .passed(.milliseconds(3))) }
                    return (.screenSharing, await Self.openPort(host: tailnetHost))
                }
                if let home {
                    group.addTask { (.screenSharingHome, await Self.openPort(host: home)) }
                }
            }
            for await (kind, outcome) in group {
                results[kind] = outcome
                if let index = steps.firstIndex(where: { $0.kind == kind }) { steps[index].outcome = outcome }
            }
        }
        summary = Self.summary(results, platform: device.platform, tailscaleActive: tailscaleActive, otherVPNActive: otherVPNActive)
        if let network { log.info("check connection ran on \(network, privacy: .public)") }
        log.info("check connection: \(results.map { "\($0.key)=\($0.value)" }.joined(separator: ", "), privacy: .public) in \(ContinuousClock.now - started, privacy: .public)")
    }

    nonisolated private static func outcome(_ availability: HostAvailability, time: Duration?, host: HostNoun) -> Outcome {
        switch availability {
        case .ready, .online: .passed(time)
        case .pairingRequired: .warning("Needs pairing", time)
        case .needsPermission: .warning("\(host.name) permission needed", time)
        case .incompatible: .warning("Update Casement Host", time)
        case .identityChanged: .failed("Different identity")
        case .unavailable, .checking: .failed(time == nil ? "No answer" : "Casement Host didn't answer")
        }
    }

    /// Whether anything accepts a TCP connection on Screen Sharing's port, and how fast.
    nonisolated private static func openPort(host: String, timeout: Duration = .seconds(4)) async -> Outcome {
        guard let port = NWEndpoint.Port(rawValue: screenSharingPort) else { return .failed("No answer") }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        let started = ContinuousClock.now
        let opened: Bool = await withCheckedContinuation { continuation in
            let once = OnceFlag()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: if once.take() { continuation.resume(returning: true) }
                case .failed, .cancelled: if once.take() { continuation.resume(returning: false) }
                case .waiting: if once.take() { continuation.resume(returning: false) }
                default: break
                }
            }
            connection.start(queue: .global(qos: .userInitiated))
            Task {
                try? await Task.sleep(for: timeout)
                if once.take() { continuation.resume(returning: false) }
            }
        }
        let elapsed = ContinuousClock.now - started
        connection.cancel()
        return opened ? .passed(elapsed) : .failed("No answer")
    }

    /// The one sentence under the steps.
    nonisolated static func summary(_ results: [Step.Kind: Outcome], platform: HostPlatform, tailscaleActive: Bool, otherVPNActive: Bool = false) -> String {
        let host = HostNoun(platform)
        func reached(_ kind: Step.Kind) -> Bool {
            switch results[kind] {
            case .passed?, .warning?: true
            default: false
            }
        }
        let privateFailed = if case .failed? = results[.privateAddress] { true } else { false }
        let routeName: String? = if reached(.localNetwork) { "the local network" }
            else if reached(.tailscale) { reached(.privateAddress) ? "Tailscale and at its private address" : "Tailscale" }
            else if reached(.savedAddress) { "its saved address" }
            else { nil }
        let order: [Step.Kind] = [.localNetwork, .tailscale, .savedAddress, .privateAddress]
        let casement: Outcome? = order.first(where: reached).flatMap { results[$0] }
        if routeName == nil, reached(.privateAddress), let casement {
            switch casement {
            case .warning(let note, _) where note == "Needs pairing":
                return "Casement Host is answering at its private address. Pair this device over Tailscale or with the pairing code first."
            case .warning(let note, _) where note == "Update Casement Host":
                return "Casement Host is answering at its private address but needs an update."
            case .warning:
                return "Casement Host is answering at its private address but needs permission on \(host.the)."
            default:
                return "Reachable at its private address."
            }
        }
        if let routeName, let casement {
            if privateFailed, case .passed = casement {
                return "Reachable over \(routeName), but not at its private address. Turn on your VPN, or check the address in Edit."
            }
            switch casement {
            case .warning(let note, _) where note == "Needs pairing":
                return "Casement Host is answering over \(routeName). It needs pairing."
            case .warning(let note, _) where note == "Update Casement Host":
                return "Casement Host is answering over \(routeName) but needs an update."
            case .warning:
                return "Casement Host is answering over \(routeName) but needs permission on \(host.the)."
            default:
                return "Reachable over \(routeName)."
            }
        }
        if case .failed("Different identity")? = results[.tailscale] ?? results[.savedAddress] ?? results[.privateAddress] {
            return "Something answered with a different identity. If you reinstalled Casement Host, forget the old one in Edit."
        }
        if !tailscaleActive {
            if privateFailed {
                return otherVPNActive
                    ? "Not reachable at its private address, and Tailscale isn't connected on \(LocalDevice.this) (another VPN is active). Check your VPN or open Tailscale, or check the address in Edit."
                    : "Not reachable at its private address, and Tailscale isn't connected on \(LocalDevice.this). Turn on your VPN or Tailscale, or check the address in Edit."
            }
            return otherVPNActive
                ? "Tailscale isn't connected on \(LocalDevice.this) (another VPN is active). Disconnect the other VPN or open Tailscale and try again."
                : "Tailscale isn't connected on \(LocalDevice.this). Open Tailscale and try again."
        }
        if privateFailed, !reached(.screenSharing) {
            return "Not reachable at its private address. Turn on your VPN, or check the address in Edit."
        }
        if reached(.screenSharing) {
            return "The Mac is reachable, but Casement Host isn't answering. Open Casement Host on the Mac."
        }
        if reached(.screenSharingHome) {
            return "The Mac answers only at its home address; it may be at its login window. Log In with Screen Sharing can reach it."
        }
        return platform == .windows
            ? "Casement Host isn't answering; the PC may be asleep, off or signed out."
            : "Casement Host isn't answering; the Mac may be asleep or at its login window."
    }
}

extension ConnectionCheck {
    /// The kind of network this device is on right now, from the system's current path.
    nonisolated static func currentNetwork() async -> String? {
        let monitor = NWPathMonitor()
        let path: NWPath = await withCheckedContinuation { continuation in
            let once = OnceFlag()
            monitor.pathUpdateHandler = { path in if once.take() { continuation.resume(returning: path) } }
            monitor.start(queue: DispatchQueue(label: "vantage.check.path"))
        }
        monitor.cancel()
        guard path.status == .satisfied else { return nil }
        if path.usesInterfaceType(.wifi) { return "Wi-Fi" }
        if path.usesInterfaceType(.cellular) { return "cellular" }
        if path.usesInterfaceType(.wiredEthernet) { return "Ethernet" }
        return nil
    }
}

/// Lets exactly one of several callbacks resume a continuation.
nonisolated private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func take() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}
