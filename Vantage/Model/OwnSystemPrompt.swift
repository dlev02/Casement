import Foundation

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
