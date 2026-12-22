import SwiftUI
import WatchKit

struct WatchContentView: View {
    @Environment(WatchSessionClient.self) private var client
    @Environment(\.scenePhase) private var scenePhase
    @State private var path: [UUID] = []

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if client.computers.isEmpty { empty } else { list }
            }
            .navigationTitle("Casement")
            .navigationDestination(for: UUID.self) { id in
                if let computer = client.computers.first(where: { $0.id == id }) {
                    WatchComputerControlView(computer: computer)
                } else {
                    ContentUnavailableView("Computer Removed", systemImage: "desktopcomputer")
                }
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active { Task { await client.refresh() } }
        }
        #if DEBUG
        .onAppear {
            if let index = WatchDebug.opens, client.computers.indices.contains(index - 1) { path = [client.computers[index - 1].id] }
        }
        #endif
    }

    private var list: some View {
        List(client.computers) { computer in
            NavigationLink(value: computer.id) {
                HStack(spacing: 10) {
                    Image(systemName: computer.symbol)
                        .font(.title3)
                        .foregroundStyle(.tint)
                        .frame(width: 30)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(computer.name)
                            .font(.headline)
                        Text(computer.kindName)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .lineLimit(2)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .refreshable { await client.refresh() }
    }

    private var empty: some View {
        ScrollView {
            ContentUnavailableView {
                Label("No Computers", systemImage: "desktopcomputer")
            } description: {
                Text(client.refreshError ?? String(localized: "Open Casement on iPhone to add a computer."))
            } actions: {
                Button { Task { await client.refresh() } } label: {
                    if client.isRefreshing { ProgressView() } else { Text("Refresh") }
                }
                .disabled(client.isRefreshing)
            }
        }
    }
}

/// Wake, Unlock, Lock and Sleep for one computer.
struct WatchComputerControlView: View {
    let computer: WatchComputer
    @Environment(WatchSessionClient.self) private var client
    @State private var running: WatchCommand?
    @State private var result: WatchCommandResult?
    @ScaledMetric(relativeTo: .footnote) private var leastHeight = 128.0
    @ScaledMetric(relativeTo: .caption2) private var statusHeight = 17.0

    private var failure: String? { result.flatMap { $0.ok ? nil : $0.message } }

    var body: some View {
        GeometryReader { space in
            ScrollView {
                VStack(spacing: 4) {
                    Grid(horizontalSpacing: 6, verticalSpacing: 6) {
                        GridRow { button(.wake); button(.unlock) }
                        GridRow { button(.lock); button(.sleep) }
                    }
                    statusLine
                }
                // Fills the screen, and scrolls once larger text needs more than it has.
                .frame(height: max(space.size.height, leastHeight))
            }
            .scrollBounceBehavior(.basedOnSize)
            .opacity(failure == nil ? 1 : 0.25)
            .accessibilityHidden(failure != nil)
        }
        .overlay {
            if let failure {
                Button { result = nil } label: { WatchFailureCard(message: failure) }
                    .buttonStyle(.plain)
                    .transition(.opacity)
            }
        }
        .animation(.default, value: result)
        .navigationTitle(computer.name)
        .task(id: result) {
            guard let result else { return }
            // A failure says what to do next, which takes longer to read.
            do { try await Task.sleep(for: .seconds(result.ok ? 4 : 9)) } catch { return }
            self.result = nil
        }
        #if DEBUG
        .task { if let command = WatchDebug.takeCommand() { run(command) } }
        #endif
    }

    /// Always there, so the buttons don't move when something is said.
    private var statusLine: some View {
        Group {
            if let result, result.ok {
                Label {
                    Text(result.message)
                } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
            } else {
                Text(computer.unlockUnavailableReason ?? " ").foregroundStyle(.secondary)
            }
        }
        .font(.caption2)
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .frame(height: statusHeight)
        .padding(.horizontal, 12) // the screen's round corners
    }

    private func button(_ command: WatchCommand) -> some View {
        Button { run(command) } label: {
            VStack(spacing: 2) {
                ZStack {
                    if running == command {
                        ProgressView()
                    } else {
                        Image(systemName: command.symbol)
                            .font(.title3)
                            .foregroundStyle(.tint)
                    }
                }
                .frame(height: 24)
                Text(command.title)
                    .font(.footnote.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.roundedRectangle(radius: 18))
        .disabled(running != nil || (command == .unlock && !computer.canUnlock))
        .accessibilityLabel("\(command.title) \(computer.name)")
        .accessibilityValue(running == command ? Text("In progress") : Text(verbatim: ""))
        .accessibilityHint(command == .unlock ? computer.unlockUnavailableReason ?? "" : "")
    }

    private func run(_ command: WatchCommand) {
        guard running == nil else { return }
        running = command
        result = nil
        Task {
            let answer = await client.send(command, to: computer)
            running = nil
            guard let answer else { return }
            result = answer
            WKInterfaceDevice.current().play(answer.ok ? .success : .failure)
            AccessibilityNotification.Announcement(answer.message).post()
        }
    }
}

/// What went wrong and what to do about it; a tap puts it away early.
private struct WatchFailureCard: View {
    let message: String

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.footnote)
                .multilineTextAlignment(.center)
                .minimumScaleFactor(0.7)
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}

private extension WatchCommand {
    var title: String {
        switch self {
        case .wake: String(localized: "Wake")
        case .unlock: String(localized: "Unlock")
        case .lock: String(localized: "Lock")
        case .sleep: String(localized: "Sleep")
        }
    }

    var symbol: String {
        switch self {
        case .wake: "sun.max.fill"
        case .unlock: "lock.open.fill"
        case .lock: "lock.fill"
        case .sleep: "moon.zzz.fill"
        }
    }
}

private extension WatchComputer {
    var symbol: String {
        if isWindows { return "pc" }
        if kindName.hasPrefix("MacBook") { return "macbook" }
        if kindName.hasPrefix("Mac Studio") { return "macstudio" }
        if kindName.hasPrefix("Mac mini") { return "macmini" }
        return "desktopcomputer"
    }

    /// What Unlock still needs, short enough for one line.
    var unlockUnavailableReason: String? {
        if canUnlock { return nil }
        return hasPassword ? String(localized: "Add account name on iPhone") : String(localized: "Save password on iPhone")
    }
}
