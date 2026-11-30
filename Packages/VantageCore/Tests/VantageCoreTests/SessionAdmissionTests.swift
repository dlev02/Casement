import Foundation
import Network
import Testing
@testable import VantageCore

/// The host's rules for letting a device in, on the module every Swift host side shares.
struct SessionAdmissionTests {
    /// Paired devices in memory, with the real pairing-code rules under a lock.
    private final class Trust: PairingAuthority, @unchecked Sendable {
        private let lock = NSLock()
        private var trusted: Set<String> = []
        private var codes = PairingCodes()
        var now = ContinuousClock.now

        @discardableResult func show() -> String { lock.withLock { codes.issue(now: now) } }
        var current: String? { lock.withLock { codes.current } }
        func isTrusted(_ publicKey: Data) -> Bool { lock.withLock { trusted.contains(DeviceIdentity.fingerprint(of: publicKey)) } }
        func consumePairingCode(_ code: String) -> PairingCheck { lock.withLock { codes.check(code, now: now).result } }
        func trust(_ publicKey: Data, name: String, model: String?) { lock.withLock { _ = trusted.insert(DeviceIdentity.fingerprint(of: publicKey)) } }
        func remove(_ publicKey: Data) { lock.withLock { _ = trusted.remove(DeviceIdentity.fingerprint(of: publicKey)) } }
    }

    private let host = DeviceIdentity()
    private let device = DeviceIdentity()

    private func hello(probe: Bool = false, filesOnly: Bool = false, nonce: Data? = AuthTranscript.randomNonce()) -> Hello {
        Hello(clientName: "iPad", deviceModel: "iPad16,6", appVersion: "1.0", clientPublicKey: device.publicKeyData, supportedCodecs: [.hevc],
              maxDecodeWidth: 4096, maxDecodeHeight: 4096, viewport: nil, isReadinessProbe: probe ? true : nil,
              features: filesOnly ? ClientFeatures(fileTransfer: true, filesOnly: true) : nil, clientNonce: nonce)
    }

    /// What the device does with a challenge: checks the host's proof, signs for `purpose`.
    private func answer(_ challenge: Challenge, hello: Hello, purpose: AuthPurpose = .screen, code: String? = nil) throws -> Authenticate {
        let signature: Data
        if let nonce = hello.clientNonce {
            _ = try HostIdentityCheck.verify(challenge, clientNonce: nonce, clientPublicKey: device.publicKeyData, expected: host.publicKeyData)
            signature = try device.sign(AuthTranscript.clientBytes(clientNonce: nonce, hostNonce: challenge.nonce, hostPublicKey: challenge.hostPublicKey,
                                                                   clientPublicKey: device.publicKeyData, purpose: purpose))
        } else {
            signature = try device.sign(AuthTranscript.bytes(nonce: challenge.nonce, hostPublicKey: challenge.hostPublicKey, clientPublicKey: device.publicKeyData))
        }
        return Authenticate(signature: signature, pairingCode: code)
    }

    private func challenged(_ hello: Hello, trust: some PairingAuthority) throws -> (Challenge, SessionAdmission.Pending) {
        guard case .challenged(let challenge, let pending) = try SessionAdmission.begin(hello: hello, identity: host, hostName: "Studio",
                                                                                         platform: .macOS, isPaired: trust.isTrusted(hello.clientPublicKey)) else {
            throw Failure.refusedEarly
        }
        return (challenge, pending)
    }

    private enum Failure: Error { case refusedEarly }

    /// Trust is read when the device says hello and again when it answers: a device removed in
    /// between (it kept a challenge waiting for that moment) doesn't get in on the earlier look.
    @Test func aDeviceRemovedWhileItsChallengeIsOutIsRefused() throws {
        let trust = Trust()
        trust.trust(device.publicKeyData, name: "iPad", model: nil)
        let hello = hello()
        let (challenge, pending) = try challenged(hello, trust: trust)
        #expect(challenge.isPaired)
        trust.remove(device.publicKeyData)
        guard case .refused(let result, _) = pending.finish(try answer(challenge, hello: hello), pairing: trust) else {
            Issue.record("a removed device was admitted")
            return
        }
        #expect(result.status == .denied && result.message?.contains("removed") == true)
    }

    @Test func pairingRequiredThenTheCodePairsThenTheDeviceIsRemembered() throws {
        let trust = Trust()
        let hello = hello()
        var (challenge, pending) = try challenged(hello, trust: trust)
        #expect(challenge.isPaired == false && challenge.hostSignature != nil && challenge.peerTailnetName == nil)
        guard case .refused(let result, let delay) = pending.finish(try answer(challenge, hello: hello), pairing: trust) else { Issue.record("admitted without a code"); return }
        #expect(result.status == .pairingRequired && delay == .zero)

        let code = trust.show()
        guard case .admitted(.screen, let newlyPaired) = pending.finish(try answer(challenge, hello: hello, code: code), pairing: trust) else { Issue.record("the code didn't pair"); return }
        #expect(newlyPaired && trust.isTrusted(device.publicKeyData) && trust.current == nil) // used up

        (challenge, pending) = try challenged(hello, trust: trust)
        #expect(challenge.isPaired)
        guard case .admitted(.screen, false) = pending.finish(try answer(challenge, hello: hello), pairing: trust) else { Issue.record("not remembered"); return }
    }

    @Test func fiveMissesBurnTheCodeAndEachMissCostsASecond() throws {
        let trust = Trust()
        let hello = hello()
        let (challenge, pending) = try challenged(hello, trust: trust)
        let code = trust.show()
        for _ in 0..<5 {
            guard case .refused(let result, let delay) = pending.finish(try answer(challenge, hello: hello, code: "000000"), pairing: trust) else { Issue.record("a wrong code paired"); return }
            #expect(result.status == .badPairingCode && result.message?.hasPrefix("Incorrect pairing code") == true && delay == .seconds(1))
        }
        #expect(trust.current == nil) // burned
        guard case .refused(let result, let delay) = pending.finish(try answer(challenge, hello: hello, code: code), pairing: trust) else { Issue.record("a burned code paired"); return }
        #expect(result.status == .badPairingCode && result.message?.hasPrefix("That pairing code has expired") == true && delay == .seconds(1))
        // A code also runs out after ten minutes; a fixed DEBUG code doesn't.
        trust.show()
        trust.now += .seconds(601)
        #expect(trust.consumePairingCode(trust.current ?? "") == .unavailable)
        var fixed = PairingCodes(fixedCode: "246810")
        fixed.issue(now: trust.now)
        #expect(fixed.check("246810", now: trust.now + .seconds(3600)).result == .accepted)
    }

    @Test func aSignatureMadeForAnAvailabilityCheckCannotOpenAScreenSession() throws {
        let trust = Trust()
        trust.trust(device.publicKeyData, name: "iPad", model: nil)
        let probe = hello(probe: true)
        var (challenge, pending) = try challenged(probe, trust: trust)
        #expect(pending.kind == .availabilityCheck)
        guard case .admitted(.availabilityCheck, false) = pending.finish(try answer(challenge, hello: probe, purpose: .probe), pairing: trust) else { Issue.record("the probe was refused"); return }
        // The same signature presented on a screen session (its hello says screen) is refused.
        let screen = hello(nonce: probe.clientNonce)
        (challenge, pending) = try SessionAdmission.begin(hello: screen, identity: host, hostName: "Studio", platform: .macOS, isPaired: true,
                                                          nonce: challenge.nonce).challenged!
        guard case .refused(let result, _) = pending.finish(try answer(challenge, hello: screen, purpose: .probe), pairing: trust) else { Issue.record("a probe's signature opened a screen"); return }
        #expect(result.status == .badSignature)
    }

    @Test func olderClientsFilesOnlySessionsAndWrongVersionsAreJudgedTheSameWay() throws {
        let trust = Trust()
        trust.trust(device.publicKeyData, name: "iPad", model: nil)
        // A build without a nonce signs the older transcript and gets an unsigned challenge.
        let old = hello(nonce: nil)
        let (challenge, pending) = try challenged(old, trust: trust)
        #expect(challenge.hostSignature == nil)
        guard case .admitted(.screen, false) = pending.finish(try answer(challenge, hello: old), pairing: trust) else { Issue.record("the older client was refused"); return }
        // Files-only needs the file channel; without it there's nothing to do.
        let files = hello(filesOnly: true)
        let (filesChallenge, filesPending) = try challenged(files, trust: trust)
        guard case .admitted(.filesOnly, false) = filesPending.finish(try answer(filesChallenge, hello: files, purpose: .files), pairing: trust) else { Issue.record("files-only refused"); return }
        var noFiles = files
        noFiles.features = ClientFeatures(filesOnly: true)
        let (noFilesChallenge, noFilesPending) = try challenged(noFiles, trust: trust)
        guard case .refused(let result, _) = noFilesPending.finish(try answer(noFilesChallenge, hello: noFiles, purpose: .files), pairing: trust) else { Issue.record("admitted with nothing to do"); return }
        #expect(result.status == .denied)
        // The wrong protocol version is turned away before any challenge.
        var wrong = hello()
        wrong.protocolVersion = VantageProtocol.version + 1
        guard case .refused(let mismatch) = try SessionAdmission.begin(hello: wrong, identity: host, hostName: "Studio", platform: .macOS, isPaired: true) else { Issue.record("challenged a wrong version"); return }
        #expect(mismatch.status == .versionMismatch)
        // Capabilities: a device that can open a file channel hears about files; one that can't doesn't.
        let abilities = SessionAdmission.HostAbilities(platform: .macOS, screenRecordingGranted: true, accessibilityGranted: true, canManageVirtualDisplay: false, dictationEngines: [.apple])
        let plain = SessionAdmission.capabilities(for: .screen, hello: hello(), host: abilities)
        #expect(plain.fileTransfer == nil && plain.dictationEngines == nil && plain.curtain == true && plain.audio == true)
        var rich = hello()
        rich.features = ClientFeatures(dictation: true, fileTransfer: true)
        let full = SessionAdmission.capabilities(for: .screen, hello: rich, host: abilities)
        #expect(full.fileTransfer == true && full.filesOnlySessions == true && full.dictationEngines == [.apple])
        #expect(SessionAdmission.screenRefusal(host: abilities) == nil)
        var ungranted = abilities
        ungranted.screenRecordingGranted = false
        #expect(SessionAdmission.screenRefusal(host: ungranted)?.status == .denied)
    }

    /// The pairing code's rules under the lockout across codes, as the Mac's trust store keeps them.
    private final class GuardedTrust: PairingAuthority, @unchecked Sendable {
        private let lock = NSLock()
        private var trusted: Set<String> = []
        private var codes = PairingCodes()
        var lockout = PairingLockout()
        var wallClock = Date(timeIntervalSinceReferenceDate: 800_000_000)

        @discardableResult func show() -> String { lock.withLock { codes.issue(now: .now) } }
        var current: String? { lock.withLock { codes.current } }
        func isTrusted(_ publicKey: Data) -> Bool { lock.withLock { trusted.contains(DeviceIdentity.fingerprint(of: publicKey)) } }
        func consumePairingCode(_ code: String) -> PairingCheck {
            lock.withLock { lockout.check(code, codes: &codes, now: .now, wallClock: wallClock).result }
        }
        func trust(_ publicKey: Data, name: String, model: String?) { lock.withLock { _ = trusted.insert(DeviceIdentity.fingerprint(of: publicKey)) } }
    }

    @Test func threeWrongCodesPausePairingAndTenLockItUntilAllowedAgain() throws {
        let trust = GuardedTrust()
        let hello = hello()
        let (challenge, pending) = try challenged(hello, trust: trust)
        func attempt(_ code: String) throws -> SessionAdmission.Outcome {
            pending.finish(try answer(challenge, hello: hello, code: code), pairing: trust, now: trust.wallClock)
        }
        func refusal(_ code: String) throws -> AuthResult? {
            if case .refused(let result, _) = try attempt(code) { result } else { nil }
        }

        // Two misses, then a pairing: the count starts over.
        trust.show()
        #expect(try refusal("000000")?.status == .badPairingCode)
        #expect(try refusal("000001")?.status == .badPairingCode)
        guard case .admitted(.screen, true) = try attempt(trust.current ?? "") else { Issue.record("the right code didn't pair"); return }
        #expect(trust.lockout == PairingLockout())

        // Three in a row pause pairing for five minutes, across new codes, and withdraw the code on show.
        let other = GuardedTrust()
        let (otherChallenge, otherPending) = try challenged(hello, trust: other)
        func miss(_ code: String = "999999") throws -> AuthResult? {
            if case .refused(let result, _) = otherPending.finish(try answer(otherChallenge, hello: hello, code: code), pairing: other, now: other.wallClock) { result } else { nil }
        }
        other.show()
        #expect(try miss()?.status == .badPairingCode)
        other.show() // a fresh code doesn't reset the count
        #expect(try miss()?.status == .badPairingCode)
        let paused = try miss()
        #expect(paused?.status == .denied && paused?.message?.contains("try again in 5 minutes") == true)
        #expect(other.current == nil)
        // While paused even the right code is refused; it doesn't add to the count.
        let code = other.show()
        other.wallClock += 60
        #expect(try miss(code)?.message?.contains("try again in 4 minutes") == true)
        #expect(other.lockout.missesSincePairing == 3)
        // The pause survives a relaunch (it's saved as it is) and a clock set back a day can't stretch it.
        let reloaded = try JSONDecoder().decode(PairingLockout.self, from: JSONEncoder().encode(other.lockout))
        #expect(reloaded == other.lockout)
        if case .paused(let until) = reloaded.state(at: other.wallClock - 86_400) {
            #expect(until <= other.wallClock - 86_400 + PairingLockout.pauseLength)
        } else { Issue.record("a clock set back ended the pause") }

        // After the pause, three more pause again (6), three more (9), and the tenth locks.
        for _ in 0..<2 {
            other.wallClock += PairingLockout.pauseLength
            other.show()
            for _ in 0..<2 { #expect(try miss()?.status == .badPairingCode) }
            #expect(try miss()?.message?.contains("paused") == true)
        }
        other.wallClock += PairingLockout.pauseLength
        other.show()
        let locked = try miss()
        #expect(locked?.status == .denied && locked?.message?.contains("Allow Pairing Again") == true)
        #expect(other.lockout.state(at: other.wallClock) == .locked)
        // Locked stays locked however long it waits; the right code does nothing.
        other.wallClock += 86_400 * 30
        let lockedCode = other.show()
        #expect(try miss(lockedCode)?.message?.contains("Allow Pairing Again") == true)
        // Someone at the Mac allows it again: the code pairs.
        other.lockout.allowAgain()
        guard case .admitted(.screen, true) = otherPending.finish(try answer(otherChallenge, hello: hello, code: lockedCode), pairing: other) else {
            Issue.record("Allow Pairing Again didn't let the code pair"); return
        }
        #expect(other.lockout == PairingLockout())
    }

    @Test func pairedDevicesConnectWhilePairingIsLocked() throws {
        let trust = GuardedTrust()
        let stranger = hello()
        let (challenge, pending) = try challenged(stranger, trust: trust)
        trust.show()
        for _ in 0..<PairingLockout.lockAfter {
            trust.wallClock += PairingLockout.pauseLength // never waits on a pause
            if trust.current == nil { trust.show() }
            _ = pending.finish(try answer(challenge, hello: stranger, code: "999999"), pairing: trust, now: trust.wallClock)
        }
        #expect(trust.lockout.state(at: trust.wallClock) == .locked)
        // A device paired before (it presents no code) is admitted as always.
        trust.trust(device.publicKeyData, name: "iPad", model: nil)
        let paired = hello()
        let (pairedChallenge, pairedPending) = try challenged(paired, trust: trust)
        #expect(pairedChallenge.isPaired)
        guard case .admitted(.screen, false) = pairedPending.finish(try answer(pairedChallenge, hello: paired), pairing: trust) else { Issue.record("a paired device was refused"); return }
    }

    // MARK: Pairing links

    /// The code and the link on show, with the real rules and lockout, as `TrustStore` keeps them.
    private final class LinkTrust: PairingAuthority, @unchecked Sendable {
        private let lock = NSLock()
        private var trusted: Set<String> = []
        var codes = PairingCodes()
        var links = PairingLinks()
        var lockout = PairingLockout()

        /// Shows a code and a link, as Pair a Device does.
        func show() -> (code: String, id: Data, secret: Data) {
            lock.withLock {
                let code = codes.issue(now: .now)
                let link = links.issue(now: .now)
                return (code, link.id, link.secret)
            }
        }
        var currentCode: String? { lock.withLock { codes.current } }
        var currentLink: Data? { lock.withLock { links.current?.id } }
        func isTrusted(_ publicKey: Data) -> Bool { lock.withLock { trusted.contains(DeviceIdentity.fingerprint(of: publicKey)) } }
        func consumePairingCode(_ code: String) -> PairingCheck {
            lock.withLock {
                let verdict = lockout.check(code, codes: &codes, now: .now, wallClock: Date())
                if verdict.result == .accepted { links.cancel() }
                return verdict.result
            }
        }
        func trust(_ publicKey: Data, name: String, model: String?) { lock.withLock { _ = trusted.insert(DeviceIdentity.fingerprint(of: publicKey)) } }
        func pairingLinkStatus(id: Data) -> PairingCheck {
            lock.withLock {
                switch lockout.state(at: Date()) {
                case .paused(let until): return .paused(until: until)
                case .locked: return .locked
                case .open: return links.status(of: id, now: .now)
                }
            }
        }
        func consumePairingProof(_ proof: Data, linkID: Data, clientBytes: Data) -> PairingCheck {
            lock.withLock {
                let result = links.consume(proof: proof, id: linkID, clientBytes: clientBytes, now: .now)
                switch result {
                case .accepted:
                    codes.cancel()
                    _ = lockout.recordPairing()
                    return .accepted
                case .incorrect:
                    let missed = lockout.recordMiss(wallClock: Date())
                    if missed != .incorrect { codes.cancel() }
                    return missed
                default:
                    return result
                }
            }
        }
    }

    /// A device's side of a link pairing: its hello names the link, it pins the key the link
    /// carried, and it proves the secret over what it signs.
    private struct LinkDevice {
        let identity = DeviceIdentity()
        let exchange: ClientHandshake
        let hello: Hello

        init(linkID: Data?, encrypted: Bool) {
            exchange = ClientHandshake(clientPublicKey: identity.publicKeyData, offersEncryption: encrypted, requiresEncryption: encrypted)
            var hello = Hello(clientName: "iPhone", deviceModel: "iPhone18,1", appVersion: "1.0", clientPublicKey: identity.publicKeyData,
                              supportedCodecs: [.hevc], maxDecodeWidth: 4096, maxDecodeHeight: 4096, viewport: nil)
            hello.pairingLink = linkID
            self.hello = exchange.prepare(hello)
        }

        func answer(_ challenge: Challenge, hostKey: Data, secret: Data?, id: Data, code: String? = nil) throws -> Authenticate {
            _ = try exchange.verify(challenge, expected: hostKey)
            let bytes = exchange.transcript(for: challenge, purpose: .screen)
            return Authenticate(signature: try identity.sign(bytes), pairingCode: code,
                                pairingProof: secret.map { PairingLink.proof(secret: $0, id: id, clientBytes: bytes) })
        }
    }

    private func begin(_ device: LinkDevice, trust: LinkTrust, peer: PeerReach) throws -> SessionAdmission.Begin {
        try SessionAdmission.begin(hello: device.hello, identity: host, hostName: "Studio", platform: .macOS,
                                   isPaired: trust.isTrusted(device.identity.publicKeyData), peer: peer,
                                   linkStatus: device.hello.pairingLink.map(trust.pairingLinkStatus) ?? .unavailable)
    }

    @Test func aPairingLinkPairsOffTailscaleOnceAndTakesTheCodeWithIt() throws {
        let trust = LinkTrust()
        let shown = trust.show()
        let device = LinkDevice(linkID: shown.id, encrypted: true)
        let (challenge, pending) = try #require(try begin(device, trust: trust, peer: .privateNetwork).challenged)
        #expect(challenge.hostKeyShare != nil && !challenge.isPaired)
        guard case .admitted(.screen, true) = pending.finish(try device.answer(challenge, hostKey: host.publicKeyData, secret: shown.secret, id: shown.id),
                                                             pairing: trust) else { Issue.record("a right proof didn't pair"); return }
        #expect(trust.isTrusted(device.identity.publicKeyData) && trust.currentLink == nil && trust.currentCode == nil)
        // Used up: another device with the same link doesn't get a challenge.
        let second = LinkDevice(linkID: shown.id, encrypted: true)
        guard case .refused(let refused) = try begin(second, trust: trust, peer: .privateNetwork) else { Issue.record("a used link let a device in"); return }
        #expect(refused.status == .denied)
    }

    @Test func aWrongProofBurnsTheLinkAndCountsAsAWrongCode() throws {
        let trust = LinkTrust()
        let shown = trust.show()
        let device = LinkDevice(linkID: shown.id, encrypted: true)
        let (challenge, pending) = try #require(try begin(device, trust: trust, peer: .privateNetwork).challenged)
        let wrong = PairingLink.randomBytes(32)
        guard case .refused(let result, let delay) = pending.finish(try device.answer(challenge, hostKey: host.publicKeyData, secret: wrong, id: shown.id),
                                                                    pairing: trust) else { Issue.record("a wrong proof paired"); return }
        #expect(result.status == .denied && delay == .seconds(1) && trust.currentLink == nil)
        #expect(trust.lockout.missesSincePairing == 1 && !trust.isTrusted(device.identity.publicKeyData))
        // The right secret is no good now either.
        guard case .refused = pending.finish(try device.answer(challenge, hostKey: host.publicKeyData, secret: shown.secret, id: shown.id),
                                             pairing: trust) else { Issue.record("a burned link paired"); return }
    }

    @Test func offTailscaleTheCodeIsRefusedUncheckedAndAnUnknownLinkGetsNoChallenge() throws {
        let trust = LinkTrust()
        let shown = trust.show()
        // Naming the live link gets a challenge; answering it with the six-digit code doesn't pair,
        // doesn't use the code up and doesn't count.
        let device = LinkDevice(linkID: shown.id, encrypted: true)
        let (challenge, pending) = try #require(try begin(device, trust: trust, peer: .privateNetwork).challenged)
        guard case .refused(let result, _) = pending.finish(try device.answer(challenge, hostKey: host.publicKeyData, secret: nil, id: shown.id, code: shown.code),
                                                            pairing: trust) else { Issue.record("the code paired off Tailscale"); return }
        #expect(result.status == .denied && trust.currentCode == shown.code && trust.lockout.missesSincePairing == 0)
        // No link, or one that isn't on show: refused before any challenge.
        for id in [nil, PairingLink.randomBytes(PairingLink.idLength)] {
            guard case .refused(let early) = try begin(LinkDevice(linkID: id, encrypted: true), trust: trust, peer: .privateNetwork) else {
                Issue.record("an unpaired device off Tailscale got a challenge"); return
            }
            #expect(early.status == .denied)
        }
    }

    @Test func aProofIsBoundToItsConnectionAndALinkAlsoPairsOverTailscale() throws {
        let trust = LinkTrust()
        let shown = trust.show()
        // A proof recorded on one connection, replayed on another, is wrong (and burns the link).
        let device = LinkDevice(linkID: shown.id, encrypted: true)
        let (first, _) = try #require(try begin(device, trust: trust, peer: .privateNetwork).challenged)
        let recorded = try device.answer(first, hostKey: host.publicKeyData, secret: shown.secret, id: shown.id)
        let (secondChallenge, second) = try #require(try begin(device, trust: trust, peer: .privateNetwork).challenged)
        var replayed = try device.answer(secondChallenge, hostKey: host.publicKeyData, secret: nil, id: shown.id)
        replayed.pairingProof = recorded.pairingProof
        guard case .refused = second.finish(replayed, pairing: trust) else { Issue.record("a replayed proof paired"); return }
        #expect(trust.currentLink == nil)
        // Over Tailscale (no shares, the v2 transcript) a fresh link pairs too.
        let again = trust.show()
        let tailnet = LinkDevice(linkID: again.id, encrypted: false)
        let (challenge, pending) = try #require(try begin(tailnet, trust: trust, peer: .tailnet).challenged)
        #expect(challenge.hostKeyShare == nil)
        guard case .admitted(.screen, true) = pending.finish(try tailnet.answer(challenge, hostKey: host.publicKeyData, secret: again.secret, id: again.id),
                                                             pairing: trust) else { Issue.record("a link didn't pair over Tailscale"); return }
    }

    /// The proof's bytes, which the C# side reproduces (`GoldenVectorTests.PairingProofMatchesSwift`).
    @Test func thePairingProofMatchesItsVector() {
        let secret = Data((0..<32).map { UInt8($0) }), id = Data((0..<8).map { UInt8(0xA0 + $0) })
        let clientBytes = Data("vantage-auth-v2".utf8) + Data(repeating: 1, count: 129)
        #expect(PairingLink.proof(secret: secret, id: id, clientBytes: clientBytes).map { String(format: "%02x", $0) }.joined()
                == Self.pairingProofVector)
        let link = PairingLink(hostPublicKey: Data(repeating: 7, count: 32), id: id, secret: secret, name: "Alex's MacBook Pro", platform: .macOS,
                               port: 47820, tailnetName: "studio.tail1234.ts.net", privateAddresses: ["10.8.0.2", "192.168.1.20"])
        #expect(PairingLink(url: link.url) == link)
        #expect(PairingLink(text: "  \(link.url.absoluteString)\n") == link)
        #expect(PairingLink(url: URL(string: "vantage://pair?v=2&k=AA")!) == nil)
    }

    static let pairingProofVector = "b095c07a0d76c67c9c248a9b26eeec79bfea7bbece2995d458d048f5b7f6c531"

    /// 100.64.0.0/10 is also carrier-grade NAT's shared space and other VPNs' default range, so a
    /// peer there counts as Tailscale only when the connection reached this computer's own
    /// Tailscale address; anywhere else it's a private-network peer (encrypted, no six-digit code).
    @Test func onlyAConnectionToThisComputersTailscaleAddressCountsAsTailscale() {
        let own: Set<Data> = [Data([100, 64, 0, 1]), Data([0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1])]
        func reach(_ remote: String, at local: String?) -> PeerReach? {
            PeerReach.classify(remote: NWEndpoint.Host(remote), local: local.map { NWEndpoint.Host($0) }, ownTailscaleAddresses: own)
        }
        #expect(reach("100.64.0.9", at: "100.64.0.1") == .tailnet)
        #expect(reach("fd7a:115c:a1e0::9", at: "fd7a:115c:a1e0::1") == .tailnet)
        #expect(reach("::ffff:100.64.0.9", at: "::ffff:100.64.0.1") == .tailnet)
        // A neighbour on a carrier network, or another VPN in the same range, reaching Wi-Fi.
        #expect(reach("100.64.0.44", at: "100.64.0.41") == .privateNetwork)
        #expect(reach("100.64.0.9", at: "192.168.1.20") == .privateNetwork)
        #expect(reach("100.64.0.9", at: nil) == .privateNetwork)
        #expect(reach("fd7a:115c:a1e0::9", at: "fe80::1") == .privateNetwork)
        // A spoofed Tailscale source with Tailscale quit: no own address to have reached.
        #expect(PeerReach.classify(remote: NWEndpoint.Host("100.64.0.9"), local: NWEndpoint.Host("100.64.0.1"), ownTailscaleAddresses: []) == .privateNetwork)
        #expect(reach("192.168.1.30", at: "192.168.1.20") == .privateNetwork)
        #expect(reach("10.8.0.3", at: "100.64.0.1") == .privateNetwork)
        #expect(reach("127.0.0.1", at: "127.0.0.1") == .loopback)
        #expect(reach("203.0.113.7", at: "100.64.0.1") == nil)
        #expect(reach("2001:db8::7", at: "fd7a:115c:a1e0::1") == nil)
        // Before the connection starts: Tailscale's range always gets that far, private addresses
        // only while the host takes them, public addresses never.
        #expect(PeerReach.mayAccept(remote: NWEndpoint.Host("100.64.0.44"), acceptsPrivate: false, acceptsLoopback: false))
        #expect(!PeerReach.mayAccept(remote: NWEndpoint.Host("192.168.1.30"), acceptsPrivate: false, acceptsLoopback: false))
        #expect(PeerReach.mayAccept(remote: NWEndpoint.Host("192.168.1.30"), acceptsPrivate: true, acceptsLoopback: false))
        #expect(!PeerReach.mayAccept(remote: NWEndpoint.Host("203.0.113.7"), acceptsPrivate: true, acceptsLoopback: true))
        #expect(!PeerReach.mayAccept(remote: NWEndpoint.Host("127.0.0.1"), acceptsPrivate: true, acceptsLoopback: false))
    }
}

private extension SessionAdmission.Begin {
    var challenged: (Challenge, SessionAdmission.Pending)? {
        if case .challenged(let challenge, let pending) = self { (challenge, pending) } else { nil }
    }
}
