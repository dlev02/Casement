import Foundation
import Testing
@testable import VantageCore

/// Apple Account pairing's rules, with the secret handed to each side by an injected store (iCloud
/// Keychain can't run in tests): the host's admission (`SessionAdmission`), its gate
/// (`AccountPairingGate`) and keeper, and what a device does with the item it finds.
struct AccountPairingTests {
    /// The host's trust as `TrustStore` keeps it: the code, the lockout and the account gate under
    /// one lock, with how each device paired.
    private final class Host: PairingAuthority, @unchecked Sendable {
        let identity = DeviceIdentity()
        let store = MemoryAccountPairingStore()
        private let lock = NSLock()
        private(set) var paired: [String: PairingMethod] = [:]
        var codes = PairingCodes()
        var lockout = PairingLockout()
        var gate = AccountPairingGate()

        func turnOn() throws -> AccountPairingSecret {
            let secret = try AccountPairingKeeper.turnOn(store: store, hostPublicKey: identity.publicKeyData, name: "Studio")
            lock.withLock { gate.setSecret(secret) }
            return secret
        }

        func turnOff() throws {
            try AccountPairingKeeper.turnOff(store: store, hostPublicKey: identity.publicKeyData)
            lock.withLock { gate.setSecret(nil) }
        }

        func remove(_ device: DeviceIdentity) {
            let fingerprint = DeviceIdentity.fingerprint(of: device.publicKeyData)
            lock.withLock {
                paired[fingerprint] = nil
                gate.deviceRemoved(fingerprint)
            }
        }

        func isTrusted(_ publicKey: Data) -> Bool { lock.withLock { paired[DeviceIdentity.fingerprint(of: publicKey)] != nil } }
        func consumePairingCode(_ code: String) -> PairingCheck {
            lock.withLock { lockout.check(code, codes: &codes, now: .now, wallClock: Date()).result }
        }
        func trust(_ publicKey: Data, name: String, model: String?) { trust(publicKey, name: name, model: model, method: .code) }
        func trust(_ publicKey: Data, name: String, model: String?, method: PairingMethod) {
            let fingerprint = DeviceIdentity.fingerprint(of: publicKey)
            lock.withLock {
                paired[fingerprint] = method
                if method != .appleAccount { gate.devicePairedByHand(fingerprint) }
            }
        }
        func pairingLinkStatus(id: Data) -> PairingCheck {
            lock.withLock {
                switch lockout.state(at: Date()) {
                case .paused(let until): .paused(until: until)
                case .locked: .locked
                case .open: gate.status(of: id)
                }
            }
        }
        func consumeAccountPairingProof(_ proof: Data, clientPublicKey: Data, clientBytes: Data) -> PairingCheck {
            lock.withLock {
                gate.check(proof: proof, clientPublicKey: clientPublicKey, clientBytes: clientBytes, lockout: &lockout, wallClock: Date()).result
            }
        }
        func method(of device: DeviceIdentity) -> PairingMethod? { lock.withLock { paired[DeviceIdentity.fingerprint(of: device.publicKeyData)] } }
    }

    /// A device signed in to the same Apple Account: it reads the item for the key the computer
    /// proves it holds, and proves the secret over what it signs, as `ClientSession` does.
    private struct Device {
        let identity = DeviceIdentity()
        let store: MemoryAccountPairingStore

        init(holding secrets: [AccountPairingSecret]) {
            store = MemoryAccountPairingStore(secrets)
        }

        struct Connection {
            let exchange: ClientHandshake
            let hello: Hello
            let named: AccountPairingSecret?
        }

        /// The hello; off Tailscale (`keyOnRecord` set) it names the secret held for that key.
        func connect(offTailscale: Bool, keyOnRecord: Data?) throws -> Connection {
            let exchange = ClientHandshake(clientPublicKey: identity.publicKeyData, offersEncryption: offTailscale, requiresEncryption: offTailscale)
            var hello = exchange.prepare(Hello(clientName: "iPhone", deviceModel: "iPhone18,1", appVersion: "1.0", clientPublicKey: identity.publicKeyData,
                                               supportedCodecs: [.hevc], maxDecodeWidth: 4096, maxDecodeHeight: 4096, viewport: nil))
            let named = offTailscale ? try keyOnRecord.flatMap { try store.secret(forHostKey: $0) } : nil
            hello.pairingLink = named?.id
            return Connection(exchange: exchange, hello: hello, named: named)
        }

        /// Checks the challenge, then proves the secret held for the verified key (nil: no proof).
        func answer(_ challenge: Challenge, on connection: Connection, keyOnRecord: Data?, code: String? = nil) throws -> Authenticate {
            let key = try connection.exchange.verify(challenge, expected: keyOnRecord)
            let bytes = connection.exchange.transcript(for: challenge, purpose: .screen)
            let secret = challenge.isPaired || code != nil ? nil : try store.secret(forHostKey: key)
            return Authenticate(signature: try identity.sign(bytes), pairingCode: code,
                                pairingProof: secret.map { AccountPairing.proof($0, clientBytes: bytes) })
        }
    }

    private func begin(_ connection: Device.Connection, device: Device, host: Host, peer: PeerReach) throws -> SessionAdmission.Begin {
        try SessionAdmission.begin(hello: connection.hello, identity: host.identity, hostName: "Studio", platform: .macOS,
                                   isPaired: host.isTrusted(device.identity.publicKeyData), peer: peer,
                                   linkStatus: connection.hello.pairingLink.map(host.pairingLinkStatus) ?? .unavailable)
    }

    /// One whole attempt over Tailscale with no key on record (the first connection to a computer
    /// added from the tailnet).
    private func attempt(_ device: Device, host: Host, code: String? = nil) throws -> SessionAdmission.Outcome {
        let connection = try device.connect(offTailscale: false, keyOnRecord: nil)
        guard case .challenged(let challenge, let pending) = try begin(connection, device: device, host: host, peer: .tailnet) else {
            throw Failure.refusedEarly
        }
        return pending.finish(try device.answer(challenge, on: connection, keyOnRecord: nil, code: code), pairing: host)
    }

    private enum Failure: Error { case refusedEarly }

    @Test func aDeviceOnTheSameAppleAccountPairsWithoutACodeAndTheSecretStays() throws {
        let host = Host()
        let secret = try host.turnOn()
        #expect(host.store.all == [secret])
        // The device has never seen this computer: the key comes from the challenge, and the item
        // the person's own Keychain holds for exactly that key authenticates it.
        let phone = Device(holding: [secret])
        guard case .admitted(.screen, true) = try attempt(phone, host: host) else { Issue.record("didn't pair through the account"); return }
        #expect(host.method(of: phone.identity) == .appleAccount)
        // Not used up: the next device on the account pairs too, and the item is still there.
        let pad = Device(holding: [secret])
        guard case .admitted(.screen, true) = try attempt(pad, host: host) else { Issue.record("the second device didn't pair"); return }
        #expect(host.store.all == [secret] && host.lockout.missesSincePairing == 0)
        // Paired now: no proof, no pairing.
        guard case .admitted(.screen, false) = try attempt(phone, host: host) else { Issue.record("a paired device wasn't let in"); return }
    }

    @Test func removingADeviceSticksUntilItPairsWithACode() throws {
        let host = Host()
        let secret = try host.turnOn()
        host.codes.issue(now: .now)
        let phone = Device(holding: [secret])
        guard case .admitted(_, true) = try attempt(phone, host: host) else { Issue.record("didn't pair"); return }
        host.remove(phone.identity)
        // It still holds the secret, and its proof is right, but it gets the code prompt, and that
        // costs nothing toward the lockout.
        guard case .refused(let result, let delay) = try attempt(phone, host: host) else { Issue.record("a removed device paired itself again"); return }
        #expect(result.status == .pairingRequired && delay == .zero && !host.isTrusted(phone.identity.publicKeyData))
        #expect(host.lockout.missesSincePairing == 0)
        // Pairing it again by hand (here the code) clears the mark.
        let code = try #require(host.codes.current)
        guard case .admitted(_, true) = try attempt(phone, host: host, code: code) else { Issue.record("the code didn't pair"); return }
        #expect(host.method(of: phone.identity) == .code && !host.gate.isRemoved(DeviceIdentity.fingerprint(of: phone.identity.publicKeyData)))
    }

    @Test func turningItOffDeletesTheItemAndOnMakesANewSecretAStaleOneCostsNothing() throws {
        let host = Host()
        let first = try host.turnOn()
        try host.turnOff()
        #expect(host.store.all.isEmpty)
        // Off: a device still holding the old item (iCloud hasn't caught up) meets the code prompt.
        let phone = Device(holding: [first])
        guard case .refused(let off, _) = try attempt(phone, host: host) else { Issue.record("paired with the feature off"); return }
        #expect(off.status == .pairingRequired)
        // On again: a new id and secret, and the old item is no good. It isn't a wrong guess either.
        let second = try host.turnOn()
        #expect(second.id != first.id && second.secret != first.secret && host.store.all == [second])
        guard case .refused(let stale, let delay) = try attempt(phone, host: host) else { Issue.record("a replaced secret paired"); return }
        #expect(stale.status == .pairingRequired && delay == .zero && host.lockout.missesSincePairing == 0)
        // Once iCloud brings the new item, it pairs.
        guard case .admitted(_, true) = try attempt(Device(holding: [second]), host: host) else { Issue.record("the new secret didn't pair"); return }
        // Launch with the feature on reuses what's stored, bringing the name up to date.
        let resumed = try AccountPairingKeeper.resume(store: host.store, hostPublicKey: host.identity.publicKeyData, name: "Studio Mac")
        #expect(resumed.id == second.id && resumed.secret == second.secret && host.store.all.first?.name == "Studio Mac")
    }

    @Test func aWrongProofCountsTowardTheLockoutAndNothingPairsWhilePaused() throws {
        let host = Host()
        let secret = try host.turnOn()
        // The right id with the wrong secret: a forgery or a bug, never iCloud being slow.
        var forged = secret
        forged.secret = PairingLink.randomBytes(PairingLink.secretLength)
        let attacker = Device(holding: [forged])
        for miss in 1...PairingLockout.pauseAfter {
            guard case .refused(let result, let delay) = try attempt(attacker, host: host) else { Issue.record("a wrong proof paired"); return }
            #expect(delay == .seconds(1))
            #expect(result.status == (miss < PairingLockout.pauseAfter ? .pairingRequired : .denied))
        }
        #expect(host.lockout.missesSincePairing == PairingLockout.pauseAfter)
        // Paused: the right secret doesn't pair either, and it isn't counted.
        guard case .refused(let paused, _) = try attempt(Device(holding: [secret]), host: host) else { Issue.record("paired while paused"); return }
        #expect(paused.status == .denied && paused.message?.contains("paused") == true)
        #expect(host.lockout.missesSincePairing == PairingLockout.pauseAfter)
    }

    @Test func aComputerWithAnotherKeyGetsNoProof() throws {
        let host = Host()
        _ = try host.turnOn()
        // The device holds an item for another computer only (or the one in front of it isn't the
        // one it claims to be): there's no item for the key this computer proves, so no proof goes.
        let other = AccountPairingSecret.make(hostPublicKey: DeviceIdentity().publicKeyData, name: "Laptop")
        let phone = Device(holding: [other])
        let connection = try phone.connect(offTailscale: false, keyOnRecord: nil)
        let (challenge, pending) = try #require(try begin(connection, device: phone, host: host, peer: .tailnet).challenged)
        let auth = try phone.answer(challenge, on: connection, keyOnRecord: nil)
        #expect(auth.pairingProof == nil)
        guard case .refused(let result, _) = pending.finish(auth, pairing: host) else { Issue.record("paired without a proof"); return }
        #expect(result.status == .pairingRequired)
        // A store never answers for a key it holds no item for, even under the same fingerprint.
        #expect(try phone.store.secret(forHostKey: host.identity.publicKeyData) == nil)
        var collision = other
        collision.hostPublicKey = DeviceIdentity().publicKeyData
        #expect(try MemoryAccountPairingStore([other]).secret(forHostKey: collision.hostPublicKey) == nil)
    }

    @Test func offTailscaleTheHelloNamesTheSecretAndThePairingIsSealed() throws {
        let host = Host()
        let secret = try host.turnOn()
        let phone = Device(holding: [secret])
        let key = host.identity.publicKeyData
        // Off Tailscale only a key on record is ever used (no trust on first use there); with it,
        // the hello names the secret held for it, which gets the device a sealed challenge.
        let connection = try phone.connect(offTailscale: true, keyOnRecord: key)
        #expect(connection.hello.pairingLink == secret.id)
        let (challenge, pending) = try #require(try begin(connection, device: phone, host: host, peer: .privateNetwork).challenged)
        #expect(challenge.hostKeyShare != nil && pending.sessionKeys != nil)
        guard case .admitted(.screen, true) = pending.finish(try phone.answer(challenge, on: connection, keyOnRecord: key), pairing: host) else {
            Issue.record("didn't pair off Tailscale"); return
        }
        // Naming nothing, or a secret that's been replaced, gets no challenge.
        let stranger = Device(holding: [])
        guard case .refused(let none) = try begin(try stranger.connect(offTailscale: true, keyOnRecord: key), device: stranger, host: host,
                                                  peer: .privateNetwork) else { Issue.record("an unpaired device got a challenge"); return }
        #expect(none.status == .denied)
        _ = try host.turnOn()
        let late = Device(holding: [secret])
        guard case .refused(let stale) = try begin(try late.connect(offTailscale: true, keyOnRecord: key), device: late, host: host,
                                                   peer: .privateNetwork) else { Issue.record("a replaced secret got a challenge"); return }
        #expect(stale.status == .denied)
        // A wrong proof off Tailscale is refused with what to do there, and counts.
        let current = try #require(host.store.all.first)
        var forged = current
        forged.secret = PairingLink.randomBytes(PairingLink.secretLength)
        let attacker = Device(holding: [forged])
        let attempt = try attacker.connect(offTailscale: true, keyOnRecord: key)
        let (forgedChallenge, forgedPending) = try #require(try begin(attempt, device: attacker, host: host, peer: .privateNetwork).challenged)
        guard case .refused(let wrong, _) = forgedPending.finish(try attacker.answer(forgedChallenge, on: attempt, keyOnRecord: key), pairing: host) else {
            Issue.record("a wrong proof paired"); return
        }
        #expect(wrong.status == .denied && host.lockout.missesSincePairing == 1)
    }

    @Test func aProofIsBoundToItsConnectionAndToItsKind() throws {
        let host = Host()
        let secret = try host.turnOn()
        let phone = Device(holding: [secret])
        // Recorded on one connection, replayed on another: wrong.
        let first = try phone.connect(offTailscale: false, keyOnRecord: nil)
        let (firstChallenge, _) = try #require(try begin(first, device: phone, host: host, peer: .tailnet).challenged)
        let recorded = try phone.answer(firstChallenge, on: first, keyOnRecord: nil)
        let second = try phone.connect(offTailscale: false, keyOnRecord: nil)
        let (secondChallenge, pending) = try #require(try begin(second, device: phone, host: host, peer: .tailnet).challenged)
        var replayed = try phone.answer(secondChallenge, on: second, keyOnRecord: nil)
        replayed.pairingProof = recorded.pairingProof
        guard case .refused = pending.finish(replayed, pairing: host) else { Issue.record("a replayed proof paired"); return }
        #expect(host.lockout.missesSincePairing == 1)
        // A pairing link's proof made with the same secret isn't an account proof.
        #expect(PairingLink.proof(secret: secret.secret, id: secret.id, clientBytes: Data()) != AccountPairing.proof(secret, clientBytes: Data()).suffix(32))
    }

    @Test func theItemRoundTripsAndTheProofMatchesItsVector() {
        let secret = AccountPairingSecret(hostPublicKey: Data(repeating: 7, count: 32), name: "Alex's MacBook Pro",
                                          id: Data((0..<8).map { UInt8(0xA0 + $0) }), secret: Data((0..<32).map { UInt8($0) }))
        #expect(AccountPairingSecret(encoded: secret.encoded) == secret)
        #expect(AccountPairingSecret(encoded: Data("{\"v\":2}".utf8)) == nil)
        var short = secret
        short.secret = Data(repeating: 1, count: 16)
        #expect(AccountPairingSecret(encoded: short.encoded) == nil)
        let clientBytes = Data("vantage-auth-v2".utf8) + Data(repeating: 1, count: 129)
        let proof = AccountPairing.proof(secret, clientBytes: clientBytes)
        #expect(proof.count == AccountPairing.proofLength && proof.prefix(8) == secret.id)
        #expect(proof.map { String(format: "%02x", $0) }.joined() == Self.proofVector)
    }

    /// `a0…a7` then HMAC-SHA256(HKDF-SHA256(00…1f, salt a0…a7, "casement-account-pair-v1"),
    /// "casement-account-proof-v1" ‖ "vantage-auth-v2" ‖ 129 × 01), reproduced independently with Python's hmac/hashlib.
    static let proofVector = "a0a1a2a3a4a5a6a78a3f50594b5c2d0c48aa91e5f0bd6561b6b6fa71c0856a7dfedf5286ffb366c1"
}

private extension SessionAdmission.Begin {
    var challenged: (Challenge, SessionAdmission.Pending)? {
        if case .challenged(let challenge, let pending) = self { (challenge, pending) } else { nil }
    }
}
