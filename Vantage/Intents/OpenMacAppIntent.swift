import AppIntents
import Foundation

/// Opens a pinned Mac app straight into Casement's native App Mode.
/// Runs inside the app so App Lock stays strictly ahead of the launch.
struct OpenMacAppIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open Pinned App"
    static let description = IntentDescription("Opens Casement straight into a pinned desktop app.")
    static let supportedModes: IntentModes = .foreground(.immediate)

    @Parameter(title: "App", requestValueDialog: IntentDialog("Which pinned app do you want to open?"))
    var target: PinnedMacAppEntity

    init() {}
    init(target: PinnedMacAppEntity) { self.target = target }

    static var parameterSummary: some ParameterSummary {
        Summary("Open \(\.$target)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        PendingConnection.shared.destination = .pinnedApp(target.id)
        return .result()
    }
}
