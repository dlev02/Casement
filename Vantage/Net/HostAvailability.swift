import Foundation
import Network
import Observation
import VantageCore

enum HostAvailability: Hashable, Sendable {
    case checking, ready, online, pairingRequired, needsPermission, unavailable, incompatible, identityChanged
    var label: String {
        switch self {
        case .checking: "Checking…"
        case .ready: "Available"
        case .online: "Online"
        case .pairingRequired: "Needs pairing"
        case .needsPermission: "Permissions needed"
        case .unavailable: "Unavailable"
        case .incompatible: "Update needed"
        case .identityChanged: "Identity changed"
        }
    }
}

@MainActor enum HostAvailabilityProbe {
    static func check(_ device: SavedDevice, identity: DeviceIdentity, timeout: Duration = .seconds(5)) async -> HostAvailability {
        await probe(device, identity: identity, timeout: timeout).availability
    }

    /// The host's availability, plus the platform its challenge named (nil when it never got that
    /// far, or from an older host, which is a Mac), the model it reported once this device signed in
    /// (nil from a PC or an older host), and, for a computer that still needs pairing, whether this
    /// device holds its Apple Account pairing secret (the session would pair without a code). Checks
    /// the local network first when the computer is advertising there, since that's where a
    /// connection would go.
    static func probe(_ device: SavedDevice, identity: DeviceIdentity,
                      timeout: Duration = .seconds(5)) async -> (availability: HostAvailability, platform: HostPlatform?, model: String?, pairsThroughAccount: Bool) {
        guard !Task.isCancelled,
              let address = try? ConnectionAddress(host: device.host, port: String(device.port)),
              let port = NWEndpoint.Port(rawValue: address.port) else { return (.unavailable, nil, nil, false) }
        var saved = device
        saved.host = address.host
        let routes = HostRoute.candidates(for: saved, port: port)
        for route in routes.dropLast() {
            let result = await probe(route, device: device, identity: identity, timeout: min(timeout, route.connectTimeout))
            // Only a computer that checked out locally counts; anything odd there (an imposter on the
            // network, a refusal) is settled over the saved address instead.
            if [.ready, .online, .needsPermission].contains(result.availability) { return (result.availability, result.platform, result.model, false) }
        }
        let result = await probe(routes[routes.count - 1], device: device, identity: identity, timeout: timeout)
        return (result.availability, result.platform, result.model, result.pairsThroughAccount)
    }

    /// Why one route didn't check out, finer than `HostAvailability` (Test on save says which).
    enum Failure: Equatable, Sendable {
        /// The TCP connection never opened in time (a VPN that's off, a wrong address).
        case noAnswer
        /// Nothing listens there: the connection was refused.
        case refused
        /// The connection opened and was closed before a challenge: Casement Host closes a peer it
        /// doesn't take (Local and VPN Connections off) without a word.
        case closedEarly
        /// Something answered, but not the computer this device paired with.
        case notThisComputer
        /// The address resolved to a public one; nothing was sent.
        case publicAddress
        /// The computer didn't answer the key share: its Casement Host predates encrypted connections.
        case unencrypted
        /// Casement Host refused, saying why.
        case refusedWithMessage(String)
    }

    /// One route on its own (Check Connection, Test on save): the availability, the platform, how
    /// long the TCP connection took to open (one round trip, nil when it never opened), and why it
    /// didn't check out.
    static func probe(_ route: HostRoute, device: SavedDevice, identity: DeviceIdentity,
                      timeout: Duration) async -> (availability: HostAvailability, platform: HostPlatform?, connectTime: Duration?, failure: Failure?,
                                                   model: String?, pairsThroughAccount: Bool) {
        let channel = MessageChannel(connection: NWConnection(to: route.endpoint, using: VantageNetwork.tcpParameters()))
        let timer = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            await channel.close()
        }
        defer { timer.cancel() }
        var platform: HostPlatform?
        var model: String?
        var connectTime: Duration?
        var failure: Failure?
        /// The computer's key, verified or on record: what an Apple Account pairing item would be filed under.
        var hostKey = device.hostPublicKey
        let status: HostAvailability = await withTaskCancellationHandler {
            do {
                let started = ContinuousClock.now
                do {
                    try await channel.start()
                } catch {
                    failure = "\(error)".localizedCaseInsensitiveContains("refused") ? .refused : .noAnswer
                    return .unavailable
                }
                connectTime = ContinuousClock.now - started
                // Nothing goes to a public address, and off Tailscale a computer this device has no
                // key for isn't contacted at all: it needs pairing first.
                guard let rules = try? route.rules(on: HostRoute.pathReach(of: channel)) else {
                    failure = .publicAddress
                    return .unavailable
                }
                if device.hostPublicKey == nil, !rules.mayLearnKey { return .pairingRequired }
                let exchange = ClientHandshake(clientPublicKey: identity.publicKeyData, offersEncryption: rules.offersEncryption,
                                               requiresEncryption: rules.requiresEncryption)
                try await channel.send(.hello(exchange.prepare(Hello(clientName: "Casement availability", deviceModel: "client", appVersion: "1.0",
                    clientPublicKey: identity.publicKeyData, supportedCodecs: [.hevc, .h264], maxDecodeWidth: 0,
                    maxDecodeHeight: 0, viewport: nil, isReadinessProbe: true))))
                let response: Message?
                do { response = try await channel.receive() } catch {
                    failure = .closedEarly
                    return .unavailable
                }
                guard let response else {
                    failure = .closedEarly
                    return .unavailable
                }
                if case .authResult(let result) = response {
                    if result.status == .versionMismatch { return .incompatible }
                    failure = result.message.map(Failure.refusedWithMessage) ?? .closedEarly
                    // Off Tailscale a computer turns away a device it hasn't paired before any challenge.
                    return result.status == .denied ? .pairingRequired : .unavailable
                }
                guard case .challenge(let challenge) = response else { return .unavailable }
                platform = challenge.hostPlatform
                // This runs in the background, so it signs nothing for a host that can't prove it's
                // the one this device was paired with (and the signature is good for a probe only).
                do {
                    hostKey = try exchange.verify(challenge, expected: device.hostPublicKey)
                } catch HostIdentityCheck.Failure.unsigned {
                    return .incompatible
                } catch HostIdentityCheck.Failure.changed {
                    failure = .notThisComputer
                    return .identityChanged
                } catch HostIdentityCheck.Failure.unencrypted {
                    failure = .unencrypted
                    return .incompatible
                } catch {
                    failure = .notThisComputer
                    return .unavailable
                }
                let signature = try identity.sign(exchange.transcript(for: challenge, purpose: .probe))
                if let keys = try exchange.sessionKeys(for: challenge) { await channel.encrypt(with: keys) }
                try await channel.send(.authenticate(Authenticate(signature: signature)))
                guard case .authResult(let result)? = try await channel.receive() else { return .unavailable }
                switch result.status {
                case .pairingRequired, .badPairingCode: return .pairingRequired
                case .denied: return .needsPermission
                case .versionMismatch: return .incompatible
                case .ok:
                    model = result.hostModel
                    guard let readiness = result.readiness else { return .online }
                    return readiness.screenRecordingGranted && readiness.accessibilityGranted ? .ready : .needsPermission
                default: return .unavailable
                }
            } catch { return .unavailable }
        } onCancel: { Task { await channel.close() } }
        await channel.close()
        // Never contacts anything: the item, if any, is in this device's own Keychain.
        let pairsThroughAccount = status == .pairingRequired && hostKey.flatMap(AccountPairingItems.secret(for:)) != nil
        return (status, platform, connectTime, failure, model, pairsThroughAccount)
    }
}

/// Tracks active screen, window, and input-only sessions across all scenes (iOS, macOS, visionOS)
/// so `HostAvailabilityStore` pauses background probing while any session is running and resumes
/// automatically once no active session remains.
@MainActor @Observable
final class ActiveSessionTracker {
    static let shared = ActiveSessionTracker()

    private(set) var activeIDs: Set<ObjectIdentifier> = []

    var hasActiveSession: Bool { !activeIDs.isEmpty }

    func begin(_ id: ObjectIdentifier) {
        activeIDs.insert(id)
    }

    func end(_ id: ObjectIdentifier) {
        activeIDs.remove(id)
    }
}

@MainActor @Observable final class HostAvailabilityStore {
    private(set) var statuses: [UUID: HostAvailability] = [:]
    /// The platform each device's host last said it runs; absent until a probe reaches the
    /// challenge, and for older hosts (Macs).
    private(set) var platforms: [UUID: HostPlatform] = [:]
    /// What each computer said it is (`AuthResult.hostModel`), once a check signed in.
    private(set) var models: [UUID: String] = [:]
    private var generation = UUID()
    /// The identity each status was checked against: a status from another identity (forgotten in
    /// Edit Computer, say, or replaced) is dropped rather than shown while the new check runs.
    private var checkedKeys: [UUID: Data?] = [:]
    private let identity = ClientIdentity.current

    /// Computers whose status is from an earlier round of checks (the list was away, or a check
    /// started again), shown dimmed until their new check comes back rather than as a spinner.
    private(set) var stale: Set<UUID> = []

    func monitor(_ devices: [SavedDevice]) async {
        let id = UUID()
        generation = id
        let ids = Set(devices.map(\.id))
        let keys = Dictionary(devices.map { ($0.id, $0.hostPublicKey) }, uniquingKeysWith: { first, _ in first })
        var kept = statuses.filter { ids.contains($0.key) && $0.value != .checking && checkedKeys[$0.key] == keys[$0.key] }
        checkedKeys = keys
        stale = Set(kept.keys)
        for device in devices where kept[device.id] == nil { kept[device.id] = .checking }
        statuses = kept
        defer { if generation == id { stale = Set(statuses.keys) } }
        while !Task.isCancelled {
            for start in stride(from: 0, to: devices.count, by: 4) {
                guard !Task.isCancelled else { return }
                let batch = Array(devices[start..<min(start + 4, devices.count)])
                await withTaskGroup(of: (UUID, HostAvailability, HostPlatform?, String?).self) { group in
                    for device in batch {
                        group.addTask { [identity] in
                            let result = await HostAvailabilityProbe.probe(device, identity: identity)
                            return (device.id, result.availability, result.platform, result.model)
                        }
                    }
                    for await (deviceID, status, platform, model) in group {
                        guard !Task.isCancelled, generation == id else { return }
                        statuses[deviceID] = status
                        stale.remove(deviceID)
                        if let platform { platforms[deviceID] = platform }
                        if let model, models[deviceID] != model { models[deviceID] = model }
                    }
                }
            }
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
        }
    }
}
