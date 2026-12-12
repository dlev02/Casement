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
        .frame(width: 520, alignment: .leading)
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
            Text("Compare the code with your guest first. Buttons and links can show other pages, change content or delete it. Keep the shared window in front to let them click.")
        }
    }

    private var choices: [SharedWindow] {
        (model.windows?.windows ?? []).filter {
            search.isEmpty || $0.app.localizedCaseInsensitiveContains(search) || $0.title.localizedCaseInsensitiveContains(search)
        }
    }

    @ViewBuilder private var picker: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search apps and windows", text: $search).textFieldStyle(.plain)
                if !search.isEmpty {
                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Clear Search")
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(.quaternary.opacity(0.6), in: .capsule)
            Button(action: model.refresh) { Label("Refresh", systemImage: "arrow.clockwise") }
                .labelStyle(.iconOnly)
                .buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large)
                .help("Refresh Windows")
                .keyboardShortcut("r")
                .disabled(model.loading)
        }
        List(choices, selection: $model.selection) { window in
            row(window).tag(window.id).listRowSeparator(.hidden)
        }
        .listStyle(.inset)
        .frame(height: 205)
        .clipShape(.rect(cornerRadius: 16))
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

        VStack(spacing: 10) {
            HStack {
                Text("Relay")
                Spacer()
                Picker("Relay", selection: $model.quick) {
                    Text("Quick Setup").tag(true)
                    Text("Custom Server").tag(false)
                }
                .labelsHidden()
            }
            HStack {
                Text("Expires in")
                Spacer()
                Picker("Expires in", selection: $model.duration) {
                    Text("1 hour").tag(3600)
                    Text("1 day").tag(86400)
                    Text("1 week").tag(604800)
                }
                .labelsHidden()
            }
        }
        .pickerStyle(.segmented)
        if model.quick {
            VStack(alignment: .leading, spacing: 7) {
                SecureField("Private setup code", text: $model.accessKey)
                    .textFieldStyle(.roundedBorder).controlSize(.large).privacySensitive()
                if let setup = GuestLink.quickSetup(model.accessKey) {
                    Label(setup.origin, systemImage: "network").lineLimit(1).truncationMode(.middle)
                } else if model.accessKey.isEmpty {
                    Text("Open Casement Relay on a Mac or PC with Tailscale. Type SHARE there and paste the private code here.")
                } else {
                    Text("Paste the whole line starting with casement-relay.")
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        } else {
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
            }
            .textFieldStyle(.roundedBorder)
        }
        Text("Use a relay you trust. Anyone with the link can see this window and anything you open in it until sharing ends.")
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        if let error = model.error {
            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        HStack {
            Link("Setup Guide", destination: GuestSharing.guideURL)
            Spacer()
            Button("Cancel", action: model.close).keyboardShortcut(.cancelAction).buttonStyle(.glass)
            Button("Create Link", action: model.create)
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.glassProminent)
                .disabled(model.choice == nil || (model.quick ? GuestLink.quickSetup(model.accessKey) == nil
                    : model.server.isEmpty || model.accessKey.isEmpty))
        }
        .controlSize(.large)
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
