import SwiftUI
import VantageCore

struct GuestSharingView: View {
    @Bindable var model: GuestSharing
    private var search: String { model.search }
    @State private var formHeight: CGFloat = 250
    @State private var approving: UUID?
    @State private var iconCache = WindowIconCache()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if model.sharing {
                activeShare
            } else if model.configuring, let choice = model.choice {
                settings(choice)
            } else {
                picker
            }
        }
        .padding(model.sharing ? 20 : 0)
        .frame(width: 560, alignment: .leading)
        .fixedSize()
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            Task { @MainActor in model.fitContent(size) }
        }
        .onChange(of: model.windows?.icons.keys.sorted() ?? []) { _, keys in
            iconCache.retainOnly(Set(keys))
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
        List(choices, selection: $model.selection) { window in
            row(window).tag(window.id).listRowSeparator(.hidden)
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .frame(height: 284)
        .contextMenu(forSelectionType: UUID.self) { _ in } primaryAction: { ids in
            if let id = ids.first { model.selection = id; model.configuring = true }
        }
        .overlay {
            if model.loading { ProgressView() }
            else if let error = model.error {
                Text(error).foregroundStyle(.secondary).padding()
            } else if choices.isEmpty {
                Text(search.isEmpty ? "No windows available" : "No matching windows")
                    .foregroundStyle(.secondary)
            }
        }
        .onChange(of: choices.map(\.id)) { _, ids in
            if let selected = model.selection, !ids.contains(selected) { model.selection = nil }
        }
        .onKeyPress(keys: ["r"]) { press in
            guard press.modifiers == .command else { return .ignored }
            model.refresh()
            return .handled
        }
        HStack {
            Spacer()
            Button("Cancel", action: model.close).keyboardShortcut(.cancelAction)
            Button("Next") { model.configuring = true }
                .disabled(model.choice == nil)
                .keyboardShortcut(.defaultAction)
        }
        .padding([.horizontal, .bottom], 20)
    }

    @ViewBuilder private func settings(_ choice: SharedWindow) -> some View {
        Form {
            Section { row(choice) }
            Section {
                Picker("Relay", selection: $model.quick) {
                    Text("Quick Setup").tag(true)
                    Text("Custom Server").tag(false)
                }
                if model.quick {
                    SecureField("Setup code", text: $model.accessKey, prompt: Text("Paste private code"))
                        .multilineTextAlignment(.trailing).privacySensitive()
                    if let setup = GuestLink.quickSetup(model.accessKey) {
                        LabeledContent("Server", value: setup.origin)
                    }
                } else {
                    TextField("Sharing server", text: $model.server, prompt: Text("HTTPS address"))
                        .multilineTextAlignment(.trailing)
                    SecureField("Publisher key", text: $model.accessKey, prompt: Text("Paste key"))
                        .multilineTextAlignment(.trailing).privacySensitive()
                }
                Picker("Expires in", selection: $model.duration) {
                    Text("1 hour").tag(3600)
                    Text("1 day").tag(86400)
                    Text("1 week").tag(604800)
                }
            } footer: {
                Text(guidance).fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .pickerStyle(.menu)
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height } action: { _, height in
            if height > 0 { formHeight = min(height + 12, 430) }
        }
        .frame(height: formHeight)
        HStack {
            Link("Setup Guide", destination: GuestSharing.guideURL)
            Spacer()
            Button("Back") { model.accessKey = ""; model.configuring = false }
                .keyboardShortcut(.cancelAction)
            Button("Create Link", action: model.create)
                .keyboardShortcut(.defaultAction)
                .disabled(model.choice == nil || (model.quick ? GuestLink.quickSetup(model.accessKey) == nil
                    : model.server.isEmpty || model.accessKey.isEmpty))
        }
        .padding([.horizontal, .bottom], 20)
    }

    private var guidance: String {
        if model.quick && model.accessKey.isEmpty {
            return "Type SHARE in Casement Relay on your Mac or PC, then paste the private code here."
        }
        if model.quick && GuestLink.quickSetup(model.accessKey) == nil {
            return "Paste the full line beginning with casement-relay."
        }
        return "Use a relay you trust. Anyone with the link can see this window and anything you open in it."
    }

    private func row(_ item: SharedWindow) -> some View {
        HStack(spacing: 10) {
            if let image = iconCache.image(for: item.iconID, data: model.windows?.icons[item.iconID]) {
                Image(nsImage: image).resizable().frame(width: 32, height: 32).accessibilityHidden(true)
            } else {
                Image(systemName: "macwindow").font(.title2).frame(width: 32)
            }
            Text(verbatim: item.title.isEmpty ? item.app : item.title)
                .fontWeight(.medium).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            if !item.title.isEmpty, item.title != item.app {
                Text(verbatim: item.app).foregroundStyle(.secondary).lineLimit(1)
            }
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

@MainActor private final class WindowIconCache {
    private var images: [String: NSImage] = [:]

    func image(for id: String, data: Data?) -> NSImage? {
        if let cached = images[id] { return cached }
        guard let data, let decoded = NSImage(data: data) else { return nil }
        images[id] = decoded
        return decoded
    }

    func retainOnly(_ keys: Set<String>) {
        guard !images.isEmpty else { return }
        if keys.isEmpty { images.removeAll() }
        else { images = images.filter { keys.contains($0.key) } }
    }
}
