import SwiftUI

/// Installing, updating and removing the Casement Microphone driver, for Settings → Dictation and
/// the setup window: what's installed now, the question before anything changes, and the result.
@MainActor
@Observable
final class CasementMicInstaller {
    enum Question {
        case install(isUpdate: Bool)
        case uninstall
    }

    private(set) var status: VirtualMicManager.DriverStatus?
    private(set) var isBusy = false
    private(set) var error: String?
    /// Set to ask first (`casementMicDialog`).
    var confirming: Question?

    func refresh() async {
        status = await Task.detached { VirtualMicManager.inspect() }.value
    }

    fileprivate func install(restartingAudio: Bool) {
        run { try await VirtualMicManager.installOrUpdate(restartCoreAudio: restartingAudio) }
    }

    fileprivate func uninstall(restartingAudio: Bool) {
        run {
            // Before the driver goes, or macOS picks the next input by itself.
            let monitor = VirtualMicOutput.shared.monitor!
            await monitor.hold()
            defer { monitor.resume() }
            try await VirtualMicManager.uninstall(restartCoreAudio: restartingAudio)
        }
    }

    private func run(_ action: @escaping () async throws -> Void) {
        guard !isBusy else { return }
        isBusy = true
        error = nil
        Task {
            defer { isBusy = false }
            do {
                try await action()
            } catch VirtualMicManager.ActionError.cancelled {
                // Cancelled at the administrator password.
            } catch {
                self.error = error.localizedDescription
            }
            await refresh()
        }
    }

    fileprivate var title: String {
        switch confirming {
        case .install(let isUpdate)?: isUpdate ? "Update Casement Microphone?" : "Install Casement Microphone?"
        case .uninstall?: "Uninstall Casement Microphone?"
        case nil: ""
        }
    }
}

extension View {
    /// The question before the driver is installed, updated or removed.
    func casementMicDialog(_ installer: CasementMicInstaller) -> some View {
        confirmationDialog(installer.title, isPresented: Binding(
            get: { installer.confirming != nil },
            set: { if !$0 { installer.confirming = nil } }
        ), titleVisibility: .visible, presenting: installer.confirming) { question in
            switch question {
            case .install(let isUpdate):
                Button(isUpdate ? "Update & Restart Audio" : "Install & Restart Audio") { installer.install(restartingAudio: true) }
                Button(isUpdate ? "Update Without Restarting" : "Install Without Restarting") { installer.install(restartingAudio: false) }
                Button("Cancel", role: .cancel) {}
            case .uninstall:
                Button("Uninstall & Restart Audio", role: .destructive) { installer.uninstall(restartingAudio: true) }
                Button("Uninstall Without Restarting", role: .destructive) { installer.uninstall(restartingAudio: false) }
                Button("Cancel", role: .cancel) {}
            }
        } message: { question in
            switch question {
            case .install:
                Text("Installing the audio driver asks for an administrator password. Restarting Core Audio briefly interrupts audio in apps that are playing or recording.")
            case .uninstall:
                Text("Removing the audio driver asks for an administrator password. Restarting Core Audio briefly interrupts audio in apps that are playing or recording.")
            }
        }
    }
}
