import SwiftUI
import VantageCore

/// Settings › Help: report a problem (what happened, what the report holds, the report itself
/// and Save… beside what it holds, Report a Problem… as the one action), the log's size with Clear Logs, and
/// the help and privacy pages.
struct HelpSettingsTab: View {
    let controller: HostController
    @State private var whatHappened = ""
    @State private var report: ProblemReport?
    @State private var showingReport = false
    @State private var logSize: Int?
    @State private var cleared = false

    var body: some View {
        Form {
            Section {
                TextField("What happened?", text: $whatHappened, prompt: Text("What happened?"), axis: .vertical)
                    .lineLimit(3...8)
                    .labelsHidden()
            } header: {
                Text("Report a Problem")
            }

            Section {
                if let report {
                    // Two columns in one row: nine rows of their own pushed Report a Problem… to
                    // the bottom edge of the window, past where it could be seen.
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 12, alignment: .topLeading),
                                        GridItem(.flexible(), spacing: 12, alignment: .topLeading)],
                              alignment: .leading, spacing: 10) {
                        ForEach(report.sections) { section in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Image(systemName: Self.symbol(for: section.title))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 18)
                                    .accessibilityHidden(true)
                                Text(section.summary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                } else {
                    ProgressView().controlSize(.small)
                }
            } header: {
                HStack {
                    Text("Included")
                    Spacer()
                    // Looking at or keeping the report is secondary; sending it is the section's one action.
                    Button("Show Report…") { showingReport = true }
                        .controlSize(.small)
                        .disabled(report == nil)
                    Button("Save…") { HostDiagnostics.saveReport(controller: controller, whatHappened: whatHappened) }
                        .controlSize(.small)
                        .help("Save the report as a file")
                }
            } footer: {
                HStack {
                    Spacer()
                    Button("Report a Problem…") { HostDiagnostics.openIssue(controller: controller, whatHappened: whatHappened) }
                        .buttonStyle(.borderedProminent)
                }
                .padding(.top, 4)
            }

            Section {
                LabeledContent {
                    HStack(spacing: 10) {
                        if let logSize { Text(logSize.formatted(.byteCount(style: .file))).foregroundStyle(.secondary) }
                        Button(cleared ? "Cleared" : "Clear Logs") {
                            HostDiagnostics.clearLogs()
                            cleared = true
                            Task { await refresh() }
                        }
                        .disabled(cleared)
                    }
                } label: {
                    Text("Logs")
                }
                LabeledContent("Help and FAQ") {
                    Link("Open", destination: URL(string: "https://github.com/dlev02/Casement#readme")!)
                }
                LabeledContent("Share a Window Guide") {
                    Link("Open", destination: GuestSharing.guideURL)
                }
                LabeledContent("Privacy Policy") {
                    Link("Open", destination: URL(string: "https://github.com/dlev02/Casement/blob/main/PRIVACY.md")!)
                }
            } footer: {
                Footer("Casement Host keeps a short log of what it did on this Mac, for reports. Names and addresses are left out, and nothing leaves this Mac until you send it.")
            }
        }
        .formStyle(.grouped)
        .task { await refresh() }
        .sheet(isPresented: $showingReport) {
            if let report {
                HostReportText(report: report, whatHappened: whatHappened) { showingReport = false }
            }
        }
    }

    private func refresh() async {
        report = await HostDiagnostics.makeReport(controller: controller)
        logSize = await Task.detached { LogFile.shared.sizeOnDisk() }.value
    }

    static func symbol(for title: String) -> String {
        switch title {
        case "App and Mac": "desktopcomputer"
        case "Permissions": "lock.shield"
        case "Displays": "display"
        case "Video encoder": "film"
        case "Tailscale": "network"
        case "Paired devices": "ipad.and.iphone"
        case "Settings": "gearshape"
        case "Crash and hang reports": "exclamationmark.triangle"
        default: "doc.text"
        }
    }
}

/// The report exactly as it will be saved, selectable.
private struct HostReportText: View {
    let report: ProblemReport
    let whatHappened: String
    let done: () -> Void
    @State private var text: String?

    var body: some View {
        VStack(spacing: 0) {
            if let text {
                // A text view, not a `Text`: the log runs to thousands of lines.
                TextEditor(text: .constant(text))
                    .font(.caption.monospaced())
                    .scrollContentBackground(.hidden)
                    .padding(8)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack {
                Text(report.fileName).foregroundStyle(.secondary)
                Spacer()
                Button("Done", action: done).keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 640, height: 520)
        .task {
            let report = report, whatHappened = whatHappened
            text = await Task.detached(priority: .userInitiated) { report.text(whatHappened: whatHappened) }.value
        }
    }
}
