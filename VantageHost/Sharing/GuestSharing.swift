import AppKit
import Observation
import SwiftUI
import VantageCore

/// The menu and the share window see the same link. Closing the window, quitting the host,
/// losing the source or reaching the deadline revokes it. Nothing restores a running share.
@MainActor @Observable
final class GuestSharing: NSObject, NSWindowDelegate {
    static let shared = GuestSharing()
    static let guideURL = URL(string: "https://github.com/dlev02/Casement/blob/main/GuestRelay/README.md")!
    private static let serverKey = "vantage.windowShare.server"
    private weak var controller: HostController?
    private var window: NSWindow?
    private var session: (any HostWindowSession)?
    private var runtime: GuestBroadcast?
    private var link: GuestLink?
    private var generation = UUID()
    private var work: Task<Void, Never>?
    private var approval: Task<Void, Never>?
    private var permission: GuestBroadcast.Consent?
    private var clearing: Task<Void, Never>?
    private var copiedAt: Int?
    private(set) var windows: WindowList?
    private(set) var loading = false
    private(set) var connected = false
    private(set) var paused = false
    private(set) var viewer: GuestBroadcast.Update?
    private(set) var expires = Date()
    private(set) var error: String?
    private(set) var copied = false
    var search = ""
    var configuring = false {
        didSet { updateToolbar() }
    }
    var selection: UUID?
    var duration = 3600
    var server = ""
    var accessKey = ""

    var quick = true {
        didSet { if oldValue != quick { accessKey = ""; error = nil } }
    }

    var sharing: Bool { runtime != nil }
    var choice: SharedWindow? { windows?.windows.first { $0.id == selection } }

    func show(_ controller: HostController) {
        NSApp.activate()
        if let window {
            window.deminiaturize(nil)
            window.makeKeyAndOrderFront(nil)
            return
        }
        self.controller = controller
        if !HostOptions.shared.syntheticCapture {
            server = UserDefaults.standard.string(forKey: Self.serverKey) ?? ""
        }
        quick = server.isEmpty
        let host = NSHostingController(rootView: GuestSharingView(model: self))
        // Resize after SwiftUI measures the new panel. Auto-sizing the hosting controller
        // during a picker → status transition can recurse through AppKit's constraint pass.
        host.sizingOptions = []
        let window = NSWindow(contentViewController: host)
        window.title = "Share a Window"
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.delegate = self
        window.toolbarStyle = .unified
        window.setContentSize(NSSize(width: 560, height: 380))
        self.window = window
        updateToolbar()
        window.center()
        window.makeKeyAndOrderFront(nil)
        refresh()
    }

    func fitContent(_ size: CGSize) {
        guard let window, size.width > 0, size.height > 0 else { return }
        let content = NSRect(origin: .zero, size: NSSize(width: ceil(size.width), height: ceil(size.height)))
        var frame = window.frameRect(forContentRect: content)
        guard frame.size != window.frame.size else { return }
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        window.setFrame(window.constrainFrameRect(frame, to: window.screen), display: true)
    }

    func close() { window?.close() }

    func windowWillClose(_ notification: Notification) {
        window = nil
        search = ""
        stop()
        accessKey = ""
        error = nil
    }

    /// Ask the Mac afresh. Old menu choices and local window handles are invalidated.
    func refresh() {
        guard !sharing, !loading, let controller else { return }
        windows = nil
        selection = nil
        error = nil
        guard controller.hasScreenPermission else {
            error = "Allow Screen & System Audio Recording for Casement Host in System Settings, then refresh."
            return
        }
        let picker: any HostWindowSession
        if HostOptions.shared.syntheticCapture {
            guard let make = controller.environment.makeWindowSession else { return }
            picker = make()
        } else {
            picker = MacWindowSession(browser: true)
        }
        let old = session
        session = picker
        let current = UUID()
        generation = current
        loading = true
        work = Task {
            await old?.stop()
            let choices = try? await picker.list()
            guard generation == current, !Task.isCancelled else { return }
            loading = false
            windows = choices
            if choices == nil { error = "Couldn’t read the windows on this Mac. Unlock it and try Refresh." }
            work = nil
        }
    }

    func create() {
        guard !sharing, let choice, let session else { return }
        let link: GuestLink
        do {
            if quick {
                guard let setup = GuestLink.quickSetup(accessKey) else {
                    error = "Paste the complete private setup code from Casement Relay."
                    return
                }
                link = try GuestLink(server: setup.origin, key: setup.key, duration: duration)
            } else {
                link = try GuestLink(server: server, key: accessKey, duration: duration)
            }
        } catch GuestLink.Failure.key {
            error = "Enter the 43-character publisher key from your server."
            return
        } catch {
            self.error = "Enter your sharing server’s HTTPS address without a path."
            return
        }
        error = nil
        accessKey = ""
        self.link = link
        expires = Date().addingTimeInterval(TimeInterval(link.duration))
        let current = UUID()
        generation = current
        let broadcast = GuestBroadcast(link: link, session: session, selection: choice.id, expires: expires) { [weak self] update in
            guard let self, self.generation == current else { return }
            self.changed(update)
        }
        // Only the shared window's name and icon remain while the link is active.
        windows = WindowList(windows: [choice], icons: windows?.icons.filter { $0.key == choice.iconID } ?? [:])
        runtime = broadcast
        updateToolbar()
        work = Task { await broadcast.run() }
    }

    private func changed(_ update: GuestBroadcast.Update) {
        switch update {
        case .waiting:
            permission?.revoke()
            permission = nil
            viewer = nil
            connected = true
            if !quick, !HostOptions.shared.syntheticCapture { UserDefaults.standard.set(link?.origin, forKey: Self.serverKey) }
        case .viewer:
            viewer = update
        case .paused(let paused):
            self.paused = paused
        case .ended, .windowUnavailable, .relayUnavailable:
            stop()
            switch update {
            case .windowUnavailable: error = "Sharing stopped. Open the window on this Mac and refresh."
            case .relayUnavailable:
                error = quick
                    ? "Check that Casement Relay is running. Refresh, then paste its current setup code."
                    : "Sharing stopped. Check the server address, publisher key and connection, then refresh."
            default: error = "This link has expired. Refresh to share again."
            }
        }
    }

    func allowClicks(_ allowed: Bool, viewer id: UUID) {
        guard let runtime, case .viewer(id, _, _, _) = viewer else { return }
        permission?.revoke()
        approval?.cancel()
        let grant = allowed ? runtime.newConsent() : nil
        permission = grant
        approval = Task { await runtime.allowClicks(grant, for: id) }
    }

    func bringForward() {
        guard paused, let session else { return }
        Task { await session.bringForward() }
    }

    func copyLink() {
        guard connected, let link, expires > Date() else { return }
        let board = NSPasteboard.general
        let item = NSPasteboardItem()
        item.setString(link.address, forType: .string)
        for marker in ClipboardBridge.privateMarkers { item.setData(Data(), forType: marker) }
        board.prepareForNewContents(with: .currentHostOnly)
        guard board.writeObjects([item]) else { return }
        copiedAt = board.changeCount
        copied = true
        clearing?.cancel()
        clearing = Task {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copied = false
            do { try await Task.sleep(for: .seconds(118)) } catch { return }
            clearLink()
        }
    }

    private func clearLink() {
        let board = NSPasteboard.general
        if let copiedAt, board.changeCount == copiedAt { board.prepareForNewContents(with: .currentHostOnly) }
        copiedAt = nil
        copied = false
    }

    func stop() {
        generation = UUID()
        permission?.revoke()
        permission = nil
        work?.cancel()
        work = nil
        approval?.cancel()
        approval = nil
        clearing?.cancel()
        clearing = nil
        clearLink()
        let old = runtime
        let picker = session
        runtime = nil
        configuring = false
        session = nil
        accessKey = ""
        link = nil
        connected = false
        paused = false
        viewer = nil
        loading = false
        selection = nil
        windows = nil
        Task {
            if let old { await old.stop() }
            else { await picker?.stop() }
        }
    }
}

// The host owns an AppKit window. Use the system toolbar search field so the
// title, refresh action and search share the same baseline and keyboard behavior.
extension GuestSharing: NSToolbarDelegate, NSSearchFieldDelegate {
    private func updateToolbar() {
        guard let window else { return }
        window.title = configuring && !sharing ? "Link Settings" : "Share a Window"
        if configuring || sharing {
            window.toolbar = nil
        } else {
            let toolbar = NSToolbar(identifier: "CasementSharePicker")
            toolbar.displayMode = .iconOnly
            toolbar.delegate = self
            window.toolbar = toolbar
        }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, .init("Refresh"), .init("Search")]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if id.rawValue == "Search" {
            let item = NSSearchToolbarItem(itemIdentifier: id)
            item.searchField.delegate = self
            item.searchField.stringValue = search
            item.searchField.placeholderString = "Search"
            item.preferredWidthForSearchField = 190
            return item
        }
        guard id.rawValue == "Refresh" else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = "Refresh"
        item.toolTip = "Refresh Windows (⌘R)"
        item.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Refresh Windows")
        item.target = self
        item.action = #selector(refreshFromToolbar)
        return item
    }

    @objc private func refreshFromToolbar() { refresh() }

    func controlTextDidChange(_ notification: Notification) {
        if let field = notification.object as? NSSearchField { search = field.stringValue }
    }
}
