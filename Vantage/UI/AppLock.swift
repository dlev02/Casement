import LocalAuthentication
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// How long Casement can be out of sight before it asks again (Settings → Privacy & Security).
/// Not on the Mac, which locks with the Mac itself.
enum AppLockDelay: Int, CaseIterable, Identifiable {
    case immediately = 0
    case oneMinute = 60
    case fiveMinutes = 300
    case fifteenMinutes = 900
    case oneHour = 3600

    static let settingKey = "vantage.appLockDelay"
    static let standard = AppLockDelay.fifteenMinutes

    /// What's saved, read outside a view.
    static var current: AppLockDelay {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: settingKey) != nil else { return standard }
        return AppLockDelay(rawValue: defaults.integer(forKey: settingKey)) ?? standard
    }

    var id: Int { rawValue }

    var title: LocalizedStringResource {
        switch self {
        case .immediately: "Immediately"
        case .oneMinute: "After 1 Minute"
        case .fiveMinutes: "After 5 Minutes"
        case .fifteenMinutes: "After 15 Minutes"
        case .oneHour: "After 1 Hour"
        }
    }
}

/// Gates the app behind biometric authentication when enabled.
@MainActor
@Observable
final class AppLock {
    /// One lock for the whole app: every window's list and every session share it (visionOS and
    /// the Mac open sessions in windows of their own; iPhone and iPad follow it in `AppPresence`).
    static let shared = AppLock()

    var isLocked: Bool
    var errorMessage: String?
    private var isAuthenticating = false
    #if os(macOS)
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    #endif

    init() {
        isLocked = UserDefaults.standard.bool(forKey: Self.settingKey)
        #if DEBUG
        if ClientOptions.lockPreviewStartsUnlocked { isLocked = false }
        #endif
        #if os(macOS)
        watchThisMac()
        #endif
    }

    /// Settings → Privacy & Security → Require Face ID / Touch ID.
    static let settingKey = "vantage.requireBiometrics"

    /// App Lock is on.
    var isEnabled: Bool { UserDefaults.standard.bool(forKey: Self.settingKey) }

    func authenticate() {
        guard isLocked, !isAuthenticating else { return }
        #if DEBUG
        if ClientOptions.lockPreview { return }
        #endif
        errorMessage = nil
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            errorMessage = "Device authentication is unavailable. Set up a device passcode or biometrics, then try again."
            return
        }
        isAuthenticating = true
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Unlock Casement") { success, _ in
            Task { @MainActor in
                self.isAuthenticating = false
                self.isLocked = !success
            }
        }
    }

    func lockIfNeeded() {
        if UserDefaults.standard.bool(forKey: Self.settingKey) {
            isLocked = true
        }
    }

    #if !os(macOS)
    /// A clock that keeps counting through sleep and can't be wound back from Settings.
    @ObservationIgnored private var awaySince: ContinuousClock.Instant?
    @ObservationIgnored private var protectedDataObservers: [NSObjectProtocol] = []

    /// The app has gone out of sight (on iPhone and iPad, every window of it: `AppPresence`).
    /// Starts the delay's clock, or locks now when the delay is Immediately.
    func appDidEnterBackground() {
        guard isEnabled else { return }
        if AppLockDelay.current == .immediately {
            lockIfNeeded()
        } else if awaySince == nil {
            awaySince = .now
        }
    }

    /// Call before `authenticate()` when the app comes back to the foreground.
    func appWillReturn() {
        if let awaySince, ContinuousClock.now - awaySince >= .seconds(AppLockDelay.current.rawValue) {
            lockIfNeeded()
        }
        awaySince = nil
    }

    /// The device locking takes the protected data away; if Casement is still running to hear that,
    /// it locks however long the delay, and asks again once the data is back with Casement in front.
    /// A suspended app doesn't hear it, and then only the delay counts.
    func watchProtectedData() {
        guard protectedDataObservers.isEmpty else { return }
        let center = NotificationCenter.default
        protectedDataObservers = [
            center.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.lockIfNeeded() }
            },
            center.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    if UIApplication.shared.applicationState == .active { self?.authenticate() }
                }
            },
        ]
    }
    #endif

    #if os(macOS)
    /// A Mac app is rarely "in the background" the way an iPad app is: windows sit behind others
    /// all day. So the Mac locks when the Mac itself does — its screen locks, its displays sleep,
    /// or it goes to sleep — and asks again when you're back and Vantage is in front. Sessions stay
    /// connected behind the lock.
    private func watchThisMac() {
        let lock: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor in self?.lockIfNeeded() }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        observers = [
            DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main, using: lock),
            workspace.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main, using: lock),
            workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main, using: lock),
            workspace.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main, using: lock),
            // Back at the Mac: ask straight away if Vantage is the app in front, otherwise when it
            // comes forward.
            DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in if NSApp.isActive { self?.authenticate() } }
            },
            NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.authenticate() }
            },
        ]
    }
    #endif
}

/// Casement's own system prompts: Face ID to type a password or always allow an agent, the
/// microphone. While one is up the app is inactive, and on iPhone App Lock's curtain otherwise
/// covers an inactive app (the app switcher opened from inside it shows it live); a prompt Casement
/// asked for itself shouldn't hide the screen it's about.
@MainActor
enum OwnSystemPrompt {
    private(set) static var showing = 0

    static func during<T>(_ ask: () async throws -> T) async rethrows -> T {
        showing += 1
        defer { showing -= 1 }
        return try await ask()
    }
}

/// What covers Vantage while it's locked.
struct LockOverlay: View {
    let errorMessage: String?
    let onUnlock: () -> Void

    var body: some View {
        ZStack {
            // Opaque, not a material: whatever sits under the lock must not show through.
            Rectangle().fill(.background).ignoresSafeArea()
            VStack(spacing: 32) {
                LockGlyph()
                if let errorMessage {
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 360)
                }
                Button(action: onUnlock) {
                    Label("Unlock", systemImage: Self.unlockSymbol)
                        .font(.headline)
                        .frame(minWidth: 140)
                }
                .buttonStyle(.onCardProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
            }
            .padding(32)
        }
        #if os(macOS)
        // Swallows clicks and scrolls meant for whatever is underneath, a session included.
        .contentShape(.rect)
        .onTapGesture {}
        #endif
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal) // nothing behind the lock is reachable
        .accessibilityIdentifier("appLock")
    }

    /// Says what the button will ask for.
    private static let unlockSymbol: String = {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return switch context.biometryType {
        case .faceID: "faceid"
        case .touchID: "touchid"
        case .opticID: "opticid"
        default: "lock.open.fill"
        }
    }()
}

/// The lock on its own: all the lock screen needs to say, and all the app switcher's snapshot shows.
struct LockGlyph: View {
    @ScaledMetric(relativeTo: .largeTitle) private var size = 52

    var body: some View {
        Image(systemName: "lock.fill")
            .font(.system(size: size, weight: .regular))
            .foregroundStyle(.secondary)
            .accessibilityLabel("Casement is locked")
    }
}

extension View {
    /// On the Mac, covers this window (or sheet) while Vantage is locked. The views stay alive
    /// underneath, so sessions stay connected and a half-filled sheet keeps what was typed;
    /// swapping the view out instead would disconnect them. Elsewhere nothing: iOS raises a
    /// window of its own over everything, and visionOS swaps the view.
    @ViewBuilder func appLockCurtain() -> some View {
        #if os(macOS)
        modifier(MacLockCurtain())
        #else
        self
        #endif
    }
}

#if os(macOS)
private struct MacLockCurtain: ViewModifier {
    private let lock = AppLock.shared

    func body(content: Content) -> some View {
        content
            // The lock covers the window; VoiceOver mustn't read what's under it either.
            .accessibilityHidden(lock.isLocked)
            .overlay {
                if lock.isLocked {
                    LockOverlay(errorMessage: lock.errorMessage) { lock.authenticate() }
                }
            }
    }
}
#endif
