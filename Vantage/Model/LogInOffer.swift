import Foundation
import Observation
import VantageCore

/// What a session's connecting screen offers when a Mac doesn't answer: after `notAnsweringAfter`
/// of trying, if the Mac's own Screen Sharing answers (port 5900, at its Tailscale or home
/// address), the Mac may be sitting at its login window after a restart, where Casement Host
/// isn't running yet. Then the screen offers Log In (a password and account name are saved) or
/// Save Password…. Never for a PC. Nothing is typed without the person's tap and Face ID.
///
/// Screen Sharing answers just the same on a Mac that's logged in with Casement Host quit, crashed
/// or restarting for an update, where a typed password would land in whatever app is in front. The
/// one signal the device has is Casement Host itself: it runs only inside a logged-in session, so
/// if this session reached it within `loggedInEvidence`, the Mac was logged in moments ago and
/// nothing is offered. A restart to the login window takes longer than that, so the offer still
/// comes for one. (Screen Sharing's handshake before signing in looked no help: a logged-in Mac
/// offers security types 30, 33, 36 and 35, and the login window's list hasn't been seen.)
///
/// Casement Host also says why it's going away when it can (`HostStatus.goingAway`): after
/// "quitting" (quit by hand, or relaunching for an update) the Mac stays logged in, so nothing is
/// offered for that outage at all. "Restarting" or "logging out", or nothing said (a crash or a
/// power cut looks the same), keep the rule above.
///
/// Both carry over to the next session and the next launch (`ConnectionHistory`'s
/// `hostLastReached` and `hostGoingAway`, on this device only): closing the card and opening the
/// computer again, or relaunching Casement, applies the same rule. A quit heard earlier is believed
/// for `quitBelievedFor`, since the Mac may restart to its login window meanwhile; any connection
/// clears it.
@MainActor @Observable
final class LogInOffer {
    enum Offer: Equatable { case logIn, savePassword }

    private(set) var offer: Offer?
    static let notAnsweringAfter: Duration = .seconds(4)
    /// How often Screen Sharing is asked again while the Mac stays silent and it didn't answer.
    static let recheckEvery: Duration = .seconds(10)
    /// How long after this session last reached Casement Host the Mac counts as logged in.
    nonisolated static let loggedInEvidence: Duration = .seconds(90)
    @ObservationIgnored private var check: Task<Void, Never>?
    /// When this session last had Casement Host on the line (connected, or just lost).
    @ObservationIgnored private var hostLastSeen: ContinuousClock.Instant?
    @ObservationIgnored private var wasConnected = false
    private let log = Log(.login)

    /// Whether to offer logging in, given how long ago Casement Host last answered this session.
    nonisolated static func offers(hostSeenAgo: Duration?) -> Bool {
        guard let hostSeenAgo else { return true }
        return hostSeenAgo >= loggedInEvidence
    }

    /// How long a quit heard by an earlier session (or before a relaunch) keeps Log In away. Within
    /// one session a quit holds for the whole outage; across sessions the Mac may have restarted to
    /// its login window since, so after an hour the offer comes back.
    nonisolated static let quitBelievedFor: Duration = .seconds(60 * 60)

    /// What an earlier session left for this one: how long ago it last had Casement Host on the
    /// line, and whether a quit it heard still holds.
    nonisolated static func carriedOver(lastReached: Date?, goingAway: HostGoingAway?, now: Date) -> (seenAgo: Duration?, quit: Bool) {
        guard let lastReached else { return (nil, false) }
        let ago = Duration.seconds(max(0, now.timeIntervalSince(lastReached)))
        return (ago, goingAway == .quitting && ago < quitBelievedFor)
    }

    /// The connection's state changed. `device` and `platform` are read when the check runs.
    func connectionChanged(_ state: ClientSession.State, device: @escaping @MainActor () -> SavedDevice,
                           platform: @escaping @MainActor () -> HostPlatform,
                           goingAway: @escaping @MainActor () -> HostGoingAway? = { nil },
                           earlier: @escaping @MainActor () -> (seenAgo: Duration?, quit: Bool) = { (nil, false) }) {
        if state == .connected || wasConnected { hostLastSeen = .now }
        wasConnected = state == .connected
        switch state {
        case .connecting, .reconnecting:
            guard check == nil else { return }
            check = Task { [weak self] in
                do { try await Task.sleep(for: Self.notAnsweringAfter) } catch { return }
                var saidWhy = false
                while !Task.isCancelled {
                    guard platform() != .windows else { return }
                    let computer = device()
                    let carried = earlier()
                    let seenHere = self?.hostLastSeen.map { ContinuousClock.now - $0 }
                    let seenAgo = [seenHere, carried.seenAgo].compactMap { $0 }.min()
                    if goingAway() == .quitting || carried.quit {
                        // Casement Host said it was quitting: the Mac is logged in, whatever Screen Sharing says.
                        if !saidWhy { self?.log.info("not offering Log In: Casement Host said it was quitting") }
                        saidWhy = true
                    } else if !Self.offers(hostSeenAgo: seenAgo) {
                        // Logged in moments ago: Casement Host quit or is restarting, not the login window.
                        if !saidWhy { self?.log.info("not offering Log In: Casement Host answered \(Int(seenAgo?.components.seconds ?? 0)) s ago") }
                        saidWhy = true
                    } else if await ScreenSharingReachability.answers(computer) {
                        guard !Task.isCancelled else { return }
                        self?.log.info("Screen Sharing answers and Casement Host doesn't: offering Log In")
                        self?.offer = Self.offer(for: computer)
                        return
                    }
                    do { try await Task.sleep(for: Self.recheckEvery) } catch { return }
                }
            }
        default:
            stop()
        }
    }

    /// A password or account name was saved meanwhile.
    func refresh(_ device: SavedDevice) {
        if offer != nil { offer = Self.offer(for: device) }
    }

    func stop() {
        check?.cancel()
        check = nil
        offer = nil
    }

    private static func offer(for device: SavedDevice) -> Offer {
        ScreenSharingPassword.canLogIn(device) ? .logIn : .savePassword
    }
}
