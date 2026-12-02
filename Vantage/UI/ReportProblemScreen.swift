import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers
import VantageCore

/// Settings › Report a Problem: what happened in the person's words, what the report
/// holds (each part listed, the whole file one tap away), and two ways out: Share Report (one
/// text file, through the share sheet) and Open an Issue (the bug form, prefilled with versions;
/// the person attaches the file). Nothing is sent by Casement itself.
struct ReportProblemScreen: View {
    @Environment(DeviceStore.self) private var store
    @State private var whatHappened = ""
    @State private var report: ProblemReport?
    @FocusState private var editing: Bool
    #if os(macOS)
    /// Show Report over this screen: it may be in a sheet, which pushes nothing on the Mac.
    @State private var showsReport = false
    #endif

    var body: some View {
        Form {
            Section {
                TextField("What happened?", text: $whatHappened, axis: .vertical)
                    .lineLimit(4...10)
                    .focused($editing)
                    .accessibilityIdentifier("report.whatHappened")
            }

            Section("Included") {
                if let report {
                    ForEach(report.sections) { section in
                        Label(section.summary, systemImage: Self.symbol(for: section.title))
                    }
                    #if os(macOS)
                    Button("Show Report…") { showsReport = true }
                        .accessibilityIdentifier("report.show")
                        .sheet(isPresented: $showsReport) {
                            SheetStack("Report") {
                                ReportTextScreen(report: report, whatHappened: whatHappened)
                                    .toolbar {
                                        ToolbarItem(placement: .confirmationAction) { Button("Done") { showsReport = false } }
                                    }
                            }
                            .frame(minWidth: 520, idealWidth: 640, minHeight: 480, idealHeight: 620)
                        }
                    #else
                    NavigationLink {
                        ReportTextScreen(report: report, whatHappened: whatHappened)
                    } label: {
                        Text("Show Report")
                    }
                    .accessibilityIdentifier("report.show")
                    #endif
                } else {
                    HStack { Spacer(); ProgressView(); Spacer() }
                }
            }

            Section {
                if let report {
                    ShareLink(item: ReportFile(report: report, whatHappened: whatHappened),
                              preview: SharePreview(report.fileName, image: Image(systemName: "doc.text"))) {
                        Label("Share Report…", systemImage: "square.and.arrow.up")
                    }
                    .accessibilityIdentifier("report.share")
                }
                Link(destination: ClientDiagnostics.issueURL(whatHappened: whatHappened, devices: store.devices)) {
                    Label("Open an Issue", systemImage: "arrow.up.right.square")
                }
                .accessibilityIdentifier("report.openIssue")
            } footer: {
                Text("Names and addresses are left out. Nothing leaves \(LocalDevice.this) until you share it.")
            }
        }
        .macGroupedForm()
        .navigationTitle("Report a Problem")
        #if !os(macOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        #if os(iOS)
        .scrollDismissesKeyboard(.interactively)
        #endif
        .task {
            report = await ClientDiagnostics.makeReport(devices: store.devices)
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "VantageWriteReport"), let report {
                // `-VantageWriteReport 1`: the file Share Report would make, in tmp/Report, for checking from a script.
                let folder = FileManager.default.temporaryDirectory.appending(path: "Report", directoryHint: .isDirectory)
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try? report.text(whatHappened: whatHappened).write(to: folder.appending(path: report.fileName), atomically: true, encoding: .utf8)
            }
            #endif
        }
    }

    static func symbol(for title: String) -> String {
        switch title {
        case "App and device": LocalDevice.symbol
        case "Computers and connections": "desktopcomputer"
        case "Settings": "gearshape"
        case "Crash and hang reports": "exclamationmark.triangle"
        default: "doc.text"
        }
    }
}

/// The report exactly as it will be shared, line by line (it can run to thousands of lines).
struct ReportTextScreen: View {
    let report: ProblemReport
    let whatHappened: String
    @State private var lines: [String]?

    var body: some View {
        Group {
            if let lines {
                ScrollView([.vertical]) {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(lines.indices, id: \.self) { index in
                            Text(lines[index].isEmpty ? " " : lines[index])
                                .font(.caption.monospaced())
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .textSelection(.enabled)
                    .padding()
                }
                .accessibilityIdentifier("report.text")
            } else {
                ProgressView()
            }
        }
        .navigationTitle("Report")
        #if !os(macOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task {
            let report = report, whatHappened = whatHappened
            lines = await Task.detached(priority: .userInitiated) {
                report.text(whatHappened: whatHappened).components(separatedBy: "\n")
            }.value
        }
    }
}

/// The report as one text file, made when the share sheet asks for it.
struct ReportFile: Transferable {
    let report: ProblemReport
    let whatHappened: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .plainText) { file in
            let folder = FileManager.default.temporaryDirectory.appending(path: "Report", directoryHint: .isDirectory)
            try? FileManager.default.removeItem(at: folder) // the last one shared
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appending(path: file.report.fileName)
            try file.report.text(whatHappened: file.whatHappened).write(to: url, atomically: true, encoding: .utf8)
            Log(.diagnostics).notice("report shared (\(url.lastPathComponent, privacy: .public))")
            return SentTransferredFile(url)
        }
        .suggestedFileName { $0.report.fileName }
    }
}

/// Report a Problem from a failed connection or an ended session, in a sheet.
struct ReportProblemButton: View {
    @State private var showing = false

    var body: some View {
        Button("Report a Problem…") { showing = true }
            .font(.footnote)
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("session.reportProblem")
            .sheet(isPresented: $showing) {
                SheetStack("Report a Problem") {
                    ReportProblemScreen()
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Done") { showing = false }
                            }
                        }
                }
                #if os(macOS)
                .frame(minWidth: 460, minHeight: 520)
                #endif
            }
    }
}

/// Settings › Privacy & Security › Logs: how big the log is, and Clear Logs.
struct LogsPrivacySection: View {
    @State private var size: Int?
    @State private var cleared = false

    var body: some View {
        Section {
            Button(role: .destructive) {
                ClientDiagnostics.clearLogs()
                cleared = true
                size = LogFile.shared.sizeOnDisk()
            } label: {
                LabeledContent {
                    if let size { Text(size.formatted(.byteCount(style: .file))) }
                } label: {
                    Text(cleared ? "Logs Cleared" : "Clear Logs")
                }
            }
            .disabled(cleared)
            .accessibilityIdentifier("settings.clearLogs")
            .settingsAnchor("Clear Logs")
        } header: {
            Text("Logs")
        } footer: {
            Text("A short record of what Casement did, kept on \(LocalDevice.this) for Report a Problem.")
        }
        .task { size = await Task.detached { LogFile.shared.sizeOnDisk() }.value }
    }
}

#if os(macOS)
/// Help › Report a Problem…: the same screen in a window of its own.
struct MacReportWindow: View {
    static let sceneID = "report"

    var body: some View {
        NavigationStack { ReportProblemScreen() }
            .frame(minWidth: 440, idealWidth: 520, minHeight: 480, idealHeight: 600)
            .macWindowRoot()
    }
}
#endif
