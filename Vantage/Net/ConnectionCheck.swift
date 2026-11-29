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
        enum Kind: Hashable, Sendable { case localNetwork, tailscale, savedAddress, screenSharing, screenSharingHome }
        let kind: Kind
        var outcome: Outcome = .checking
        var id: Kind { kind }

        var title: String {
            switch kind {
            case .localNetwork: "Local Network"
            case .tailscale: "Tailscale"
            case .savedAddress: "Saved Address"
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
    private let log = Logger(subsystem: "com.benjaminlevinson.vantage", category: "session")

    nonisolated static let screenSharingPort: UInt16 = 5900

    func run(_ device: SavedDevice, tailscaleActive: Bool) async {
        guard !isRunning else { return }
        isRunning = true
        defer { isRunning = false }
        summary = nil
        tailscaleIsOff = !tailscaleActive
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
        let routes = HostRoute.candidates(for: saved, port: port)
        let localRoute = routes.count > 1 ? routes.first : nil
        let savedRoute = routes[routes.count - 1]
        let home = device.platform == .windows ? nil : ScreenSharingPassword.homeAddress(of: device)

        var plan: [Step] = []
        if localRoute != nil { plan.append(Step(kind: .localNetwork)) }
        plan.append(Step(kind: savedRoute.looksPrivate ? .savedAddress : .tailscale))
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
            let savedKind: Step.Kind = savedRoute.looksPrivate ? .savedAddress : .tailscale
            group.addTask {
                let result = await HostAvailabilityProbe.probe(savedRoute, device: device, identity: identity, timeout: .seconds(6))
                return (savedKind, Self.outcome(result.availability, time: result.connectTime, host: host))
            }
            if device.platform != .windows {
                let tailnetHost = address.host
                group.addTask { (.screenSharing, await Self.openPort(host: tailnetHost)) }
                if let home {
                    group.addTask { (.screenSharingHome, await Self.openPort(host: home)) }
                }
            }
            for await (kind, outcome) in group {
                results[kind] = outcome
                if let index = steps.firstIndex(where: { $0.kind == kind }) { steps[index].outcome = outcome }
            }
        }
        summary = Self.summary(results, platform: device.platform, tailscaleActive: tailscaleActive)
        log.info("check connection: \(results.map { "\($0.key)=\($0.value)" }.joined(separator: ", "), privacy: .public) in \(ContinuousClock.now - started, privacy: .public)")
    }

    nonisolated private static func outcome(_ availability: HostAvailability, time: Duration?, host: HostNoun) -> Outcome {
        switch availability {
        case .ready, .online: .passed(time)
        case .pairingRequired: .warning("Pair to connect", time)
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
    nonisolated static func summary(_ results: [Step.Kind: Outcome], platform: HostPlatform, tailscaleActive: Bool) -> String {
        let host = HostNoun(platform)
        func reached(_ kind: Step.Kind) -> Bool {
            switch results[kind] {
            case .passed?, .warning?: true
            default: false
            }
        }
        let routeName: String? = if reached(.localNetwork) { "the local network" }
            else if reached(.tailscale) { "Tailscale" }
            else if reached(.savedAddress) { "its saved address" }
            else { nil }
        let casement = results[.localNetwork].flatMap { reached(.localNetwork) ? $0 : nil }
            ?? results[.tailscale] ?? results[.savedAddress]
        if let routeName, let casement {
            switch casement {
            case .warning(let note, _) where note == "Pair to connect":
                return "Casement Host is answering over \(routeName). Pair to connect."
            case .warning(let note, _) where note == "Update Casement Host":
                return "Casement Host is answering over \(routeName) but needs an update."
            case .warning:
                return "Casement Host is answering over \(routeName) but needs permission on \(host.the)."
            default:
                return "Reachable over \(routeName)."
            }
        }
        if case .failed("Different identity")? = results[.tailscale] ?? results[.savedAddress] {
            return "Something answered with a different identity. If you reinstalled Casement Host, forget the old one in Edit."
        }
        if !tailscaleActive {
            return "Tailscale isn't connected on \(LocalDevice.this). Open Tailscale and try again."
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
