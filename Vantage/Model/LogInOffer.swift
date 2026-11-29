import Foundation
import Observation
import VantageCore

/// What a session's connecting screen offers when a Mac doesn't answer: after `notAnsweringAfter`
/// of trying, if the Mac's own Screen Sharing answers (port 5900, at its Tailscale or home
/// address), the Mac is probably sitting at its login window after a restart, where Casement Host
/// isn't running yet. Then the screen offers Log In (a password and account name are saved) or
/// Save Password…. Never for a PC. Nothing is typed without the person's tap and Face ID: Screen
/// Sharing also reaches a Mac that's logged in with Casement Host quit, where the keys would land
/// in whatever app is in front.
@MainActor @Observable
final class LogInOffer {
    enum Offer: Equatable { case logIn, savePassword }

    private(set) var offer: Offer?
    static let notAnsweringAfter: Duration = .seconds(4)
    /// How often Screen Sharing is asked again while the Mac stays silent and it didn't answer.
    static let recheckEvery: Duration = .seconds(10)
    @ObservationIgnored private var check: Task<Void, Never>?

    /// The connection's state changed. `device` and `platform` are read when the check runs.
    func connectionChanged(_ state: ClientSession.State, device: @escaping @MainActor () -> SavedDevice,
                           platform: @escaping @MainActor () -> HostPlatform) {
        switch state {
        case .connecting, .reconnecting:
            guard check == nil else { return }
            check = Task { [weak self] in
                do { try await Task.sleep(for: Self.notAnsweringAfter) } catch { return }
                while !Task.isCancelled {
                    guard platform() != .windows else { return }
                    let computer = device()
                    if await ScreenSharingReachability.answers(computer) {
                        guard !Task.isCancelled else { return }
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
