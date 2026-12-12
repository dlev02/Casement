import Foundation
import LocalAuthentication

/// Face ID, Touch ID or Optic ID (or the device passcode) before a saved password is typed on a
/// computer: the key button, Unlock and Approve in a session, and Log In from the list. On
/// unless turned off (Settings → Privacy & Security), wherever the device can check who's holding
/// it; a device with no passcode has nothing to ask with, and types straight away.
enum PasswordConfirmation {
    static let settingKey = "vantage.confirmPasswordTyping"

    enum Outcome: Equatable {
        case confirmed
        /// Cancelled, or the person chose not to: nothing to say.
        case cancelled
        case failed(String)
    }

    static var isRequired: Bool { UserDefaults.standard.object(forKey: settingKey) as? Bool ?? true }

    /// A prompt will appear before typing.
    static var willAsk: Bool {
        guard isRequired else { return false }
        var error: NSError?
        return LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
    }

    /// "Face ID", "Touch ID" or "Optic ID"; nil where only the passcode (or nothing) can be asked.
    static let biometryName: String? = {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) else { return nil }
        switch context.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        default: return nil
        }
    }()

    /// Keep the context alive through evaluation and dismiss the system prompt if
    /// the corresponding input target goes away.
    @MainActor private final class Prompt {
        let context = LAContext()

        func evaluate(_ reason: String) async throws -> Bool {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await OwnSystemPrompt.during {
                    try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
                }
            } onCancel: {
                Task { @MainActor [self] in context.invalidate() }
            }
        }
    }

    /// Asks unless it's off or the device has no passcode.
    static func confirm(_ reason: String) async -> Outcome {
        #if DEBUG
        if ClientOptions.skipsPasswordConfirmation { return .confirmed }
        #endif
        guard isRequired else { return .confirmed }
        guard !Task.isCancelled else { return .cancelled }
        let prompt = Prompt()
        var error: NSError?
        guard prompt.context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            if (error as? LAError)?.code == .passcodeNotSet { return .confirmed }
            return .failed("Couldn't confirm your identity. Try again when this device is unlocked.")
        }
        do {
            let approved = try await prompt.evaluate(reason)
            return approved && !Task.isCancelled ? .confirmed : .cancelled
        } catch is CancellationError {
            return .cancelled
        } catch let error as LAError {
            switch error.code {
            case .userCancel, .appCancel, .systemCancel, .userFallback: return .cancelled
            default: return .failed(error.localizedDescription)
            }
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
