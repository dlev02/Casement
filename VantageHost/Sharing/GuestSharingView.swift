import SwiftUI
import VantageCore

struct GuestSharingView: View {
    @Bindable var model: GuestSharing
    @State private var search = ""
    @State private var approving: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if model.sharing {
                activeShare
            } else {
                picker
            }
        }
        .padding(20)
        .frame(width: 500, alignment: .leading)
        .fixedSize()
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            Task { @MainActor in model.fitContent(size) }
        }
        .onChange(of: model.viewer) { _, _ in approving = nil }
        .alert("Allow clicks in this window?", isPresented: Binding(get: { approving != nil }, set: { if !$0 { approving = nil } }),
               presenting: approving) { id in
            Button("Cancel", role: .cancel) {}
            Button("Allow Clicks") { model.allowClicks(true, viewer: id) }
        } message: { _ in
            Text("Compare the code with your guest first. They can press supported buttons and links, including ones that change or delete content. Keep this window in front to let them click.")
        }
    }

    private var choices: [SharedWindow] {
        (model.windows?.windows ?? []).filter {
            search.isEmpty || $0.app.localizedCaseInsensitiveContains(search) || $0.title.localizedCaseInsensitiveContains(search)
        }
    }

    @ViewBuilder private var picker: some View {
        HStack {
            TextField("Search apps and windows", text: $search)
                .textFieldStyle(.roundedBorder)
            Button(action: model.refresh) { Label("Refresh", systemImage: "arrow.clockwise") }
                .labelStyle(.iconOnly)
                .disabled(model.loading)
        }
        List(choices, selection: $model.selection) { window in
            row(window).tag(window.id)
        }
        .listStyle(.inset)
        .frame(height: 200)
        .clipShape(.rect(cornerRadius: 10))
        .overlay {
            if model.loading { ProgressView() }
            else if choices.isEmpty {
                Text(search.isEmpty ? "No windows available" : "No matching windows")
                    .foregroundStyle(.secondary)
            }
        }
        .onChange(of: choices.map(\.id)) { _, ids in
            if let selected = model.selection, !ids.contains(selected) { model.selection = nil }
        }

        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
            GridRow {
                Text("Sharing server")
                TextField("https://share.example.com", text: $model.server)
                    .accessibilityLabel("Sharing server address")
            }
            GridRow {
                Text("Publisher key")
                SecureField("Server key", text: $model.accessKey)
                    .privacySensitive()
                    .accessibilityLabel("Publisher key")
            }
            GridRow {
                Text("Expires in")
                Picker("Expires in", selection: $model.duration) {
                    Text("1 hour").tag(3600)
                    Text("1 day").tag(86400)
                    Text("1 week").tag(604800)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }
        }
        .textFieldStyle(.roundedBorder)
        Text("Use a Casement relay you trust. It supplies the browser viewer. Anyone with the link can see this window, including new content, until sharing ends.")
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        if let error = model.error {
            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        HStack {
            Link("Server Setup Guide", destination: GuestSharing.guideURL)
            Spacer()
            Button("Cancel", action: model.close).keyboardShortcut(.cancelAction)
            Button("Create Link", action: model.create)
                .keyboardShortcut(.defaultAction)
                .disabled(model.choice == nil || model.server.isEmpty || model.accessKey.isEmpty)
        }
    }

    private func row(_ item: SharedWindow) -> some View {
        HStack(spacing: 10) {
            if let data = model.windows?.icons[item.iconID], let image = NSImage(data: data) {
                Image(nsImage: image).resizable().frame(width: 32, height: 32).accessibilityHidden(true)
            } else {
                Image(systemName: "macwindow").font(.title2).frame(width: 32)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: item.title.isEmpty ? item.app : item.title).fontWeight(.medium)
                if !item.title.isEmpty, item.title != item.app { Text(verbatim: item.app).foregroundStyle(.secondary) }
            }
            .lineLimit(1)
            .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var activeShare: some View {
        if let choice = model.choice { row(choice) }
        Divider()
        if !model.connected {
            HStack { ProgressView().controlSize(.small); Text("Connecting to the server…") }
        } else {
            if case let .viewer(id, code, canPress, allowed) = model.viewer {
                HStack {
                    Label(allowed ? "Clicks Allowed" : "View Only", systemImage: allowed ? "hand.tap" : "eye")
                    Spacer()
                    Text(String(code.prefix(3)) + " " + String(code.suffix(3)))
                        .font(.title3.monospacedDigit().weight(.semibold))
                        .privacySensitive()
                        .accessibilityLabel("Connection code \(code.map(String.init).joined(separator: " "))")
                }
                if canPress {
                    if allowed {
                        Button("Stop Allowing Clicks") { model.allowClicks(false, viewer: id) }
                    } else {
                        Button("Allow Clicks…") { approving = id }
                    }
                }
            } else {
                Label("Waiting for a guest", systemImage: "person.badge.clock")
            }
            if model.paused {
                HStack {
                    Label("Window Paused", systemImage: "pause.circle")
                    Spacer()
                    Button("Bring Forward", action: model.bringForward)
                }
            }
            LabeledContent("Expires") {
                Text(model.expires, format: .dateTime.month(.abbreviated).day().hour().minute())
            }
            Text("Minimize this panel to keep sharing. Closing it ends the link.")
                .font(.callout).foregroundStyle(.secondary)
        }
        HStack {
            Button("Stop Sharing", role: .destructive, action: model.close)
            Spacer()
            Button(action: model.copyLink) {
                Label(model.copied ? "Copied" : "Copy Link", systemImage: model.copied ? "checkmark" : "link")
            }
            .disabled(!model.connected)
            .keyboardShortcut(.defaultAction)
        }
    }
}
