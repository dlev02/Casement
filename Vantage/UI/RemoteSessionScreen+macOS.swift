#if os(macOS)
import AppKit
import SwiftUI
import VantageCore

// MARK: - Mac client

extension RemoteSessionLayout {
    /// Pointer and keys go to the Mac.
    private var sendsInput: Bool {
        model.isLive && session.mayControlWindow && !model.isViewOnly && !AppLock.shared.isLocked
    }

    @ViewBuilder var macSessionSurface: some View {
        #if DEBUG
        RemoteSessionNSRepresentable(input: model.input, video: model.video, sendsInput: sendsInput,
                                     capturesShortcuts: !model.isWindowSession && model.capturesShortcuts, swapsCommandAndControl: swapsKeys,
                                     pasteModifier: host.isWindows ? .control : .command,
                                     stickyModifiers: model.stickyModifiers, screenLabel: screenLabel,
                                     onPaste: { model.pasteThroughClipboard(allowFiles: $1, modifiers: $0) },
                                     onTopEdgeReveal: { model.showsFullScreenExit = $0 },
                                     onEnteredFullScreenCapture: { model.fullScreenEntered() },
                                     keyProbe: MacSessionOptions.keyProbe ? macKeyProbe : nil)
        #else
        RemoteSessionNSRepresentable(input: model.input, video: model.video, sendsInput: sendsInput,
                                     capturesShortcuts: !model.isWindowSession && model.capturesShortcuts, swapsCommandAndControl: swapsKeys,
                                     pasteModifier: host.isWindows ? .control : .command,
                                     stickyModifiers: model.stickyModifiers, screenLabel: screenLabel,
                                     onPaste: { model.pasteThroughClipboard(allowFiles: $1, modifiers: $0) },
                                     onTopEdgeReveal: { model.showsFullScreenExit = $0 },
                                     onEnteredFullScreenCapture: { model.fullScreenEntered() })
        #endif
    }

    /// A PC follows its own "⌘ acts as Ctrl" (on unless turned off); a Mac, Settings' "Swap ⌘ and ⌃".
    private var swapsKeys: Bool {
        host.isWindows ? model.keyRemap.swapsCommandAndControl : macSwapsCommandAndControl
    }

    var showsRemoteChrome: Bool {
        model.isWindowSession && model.isLive && !session.windowPaused && !AppLock.shared.isLocked
    }

    var macTitle: String {
        if AppLock.shared.isLocked { return "Casement" }
        if model.isChoosingWindow { return "Windows on \(device.name)" }
        return model.windowTitle
    }

    var windowSubtitle: String {
        switch session.state {
        case .connected:
            var parts: [String] = []
            if model.isWindowSession {
                if !model.isChoosingWindow && !showsRemoteChrome { parts.append(device.name) }
            } else if let display = session.activeConfig?.display {
                parts.append("\(Int(display.pointWidth)) × \(Int(display.pointHeight))")
            }
            if !model.isChoosingWindow && (model.isViewOnly || model.windowIsViewOnly) { parts.append("View Only") }
            return parts.joined(separator: " · ")
        case .connecting, .authenticating: return "Connecting…"
        case .reconnecting, .suspended: return "Reconnecting…"
        case .pairingRequired: return "Pairing"
        case .failed: return "Not connected"
        case .handedOff(let handoff): return "Now on \(handoff.deviceName)"
        default: return ""
        }
    }

    @ToolbarContentBuilder var macToolbar: some ToolbarContent {
        if !model.isChoosingWindow && !showsRemoteChrome && !AppLock.shared.isLocked {
            ToolbarItemGroup(placement: .primaryAction) {
                Toggle(isOn: $model.isViewOnly) {
                    Label("View Only", systemImage: "eye")
                }
                .help("Watch \(host.the) without sending the pointer or keys")
                .accessibilityIdentifier("session.mac.viewOnly")
                .disabled(!session.mayControlWindow)
                if model.isWindowSession {
                    Toggle(isOn: Binding(get: { model.isMacAudioOn }, set: { _ in model.toggleMacAudio() })) {
                        Label("App Audio", systemImage: model.isMacAudioOn ? "speaker.wave.2.fill" : "speaker.slash")
                    }
                    .disabled(!model.isMacAudioAvailable)
                    .help("Play sound from this app, including its other windows")
                    .accessibilityIdentifier("session.mac.appAudio")
                } else {
                    Toggle(isOn: $model.capturesShortcuts) {
                        Label("Send Keyboard Shortcuts", systemImage: "command")
                    }
                    .help(model.capturesShortcuts ? "⌘Q, ⌘W and other shortcuts go to \(host.the). ⌃⌥⌘ shortcuts stay with Casement."
                                                  : "⌘Q, ⌘W, ⌘H, ⌘M and ⌘, act on Casement")
                    .accessibilityIdentifier("session.mac.captureShortcuts")
                    Menu {
                        ForEach(HostShortcut.sessionMenu(for: model.hostPlatform)) { shortcut in
                            Button { model.sendShortcut(shortcut) } label: {
                                Label(shortcut.label, systemImage: shortcut.symbol)
                            }
                        }
                        Divider()
                        Button { model.sendHostCommand(.sleepDisplay) } label: { Label("Sleep Display", systemImage: "moon") }
                        Button { model.sendHostCommand(.lockScreen) } label: { Label("Lock \(host.name)", systemImage: "lock") }
                    } label: {
                        Label(host.name, systemImage: host.symbol)
                    }
                    .help("\(host.name) shortcuts")
                    .disabled(!model.isConnected)
                }
                Button { model.isPickingFiles = true } label: {
                    Label("Send Files", systemImage: StripItem.sendFile.symbol)
                }
                .help("Send files to \(device.name)")
                .disabled(!model.canSendFiles)
            }
            // The way out stands apart from the controls.
            ToolbarSpacer(.fixed, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) {
                Button { model.disconnect() } label: {
                    Label { Text("Disconnect") } icon: { Image(systemName: StripItem.disconnect.symbol).foregroundStyle(.red) }
                }
                .help("Disconnect from \(device.name)")
                .accessibilityIdentifier("session.toolbar.disconnect")
            }
        }
    }

    #if DEBUG
    /// `-VantageKeyProbe 1`: the keys sent lately, as `session.keyProbe`'s label.
    @ViewBuilder var keyProbeElement: some View {
        if MacSessionOptions.keyProbe {
            Color.clear
                .frame(width: 1, height: 1)
                .accessibilityElement()
                .accessibilityIdentifier("session.keyProbe")
                // A label, not a value: macOS doesn't report a plain element's value to UI tests.
                .accessibilityLabel(macKeyProbe.value)
                .allowsHitTesting(false)
        }
    }
    #endif
}

/// Full screen's way out while the keyboard capture keeps the menu bar, and so the toolbar,
/// hidden: the computer's name, Exit Full Screen and Disconnect, dropped from the top when the
/// pointer rests there (`TopEdgeReveal`). Clicks on it stay on this Mac (the session view skips
/// moves over SwiftUI overlays).
struct FullScreenExitPill: View {
    let name: String
    let onExitFullScreen: () -> Void
    let onDisconnect: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(name)
                .font(.headline)
                .lineLimit(1)
                .padding(.leading, 6)
                .padding(.trailing, 4)
            Button(action: onExitFullScreen) {
                Label("Exit Full Screen", systemImage: "arrow.down.right.and.arrow.up.left")
            }
            .buttonStyle(.onCard)
            .help("Exit Full Screen (⌃⌥⌘F)")
            .accessibilityIdentifier("session.fullScreenExit.exit")
            Button(action: onDisconnect) {
                Label { Text("Disconnect") } icon: { Image(systemName: StripItem.disconnect.symbol).foregroundStyle(.red) }
            }
            .buttonStyle(.onCard)
            .help("Disconnect (⌃⌥⌘W)")
            .accessibilityIdentifier("session.fullScreenExit.disconnect")
        }
        .controlSize(.large)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .platformGlass(in: .capsule)
        .pointerStyle(.default) // the session hides the pointer over the picture only
        .accessibilityElement(children: .contain)
        .accessibilityLabel(name)
        .accessibilityIdentifier("session.fullScreenExit")
    }
}

/// The session's Mac is the one Vantage runs on: say so, since the picture shows itself and the
/// pointer comes straight back.
struct ThisMacBanner: View {
    let isViewOnly: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("You're viewing this Mac from itself").font(.callout.weight(.semibold))
                Text(isViewOnly ? "View Only is on, so the pointer and keys stay here."
                                : "The pointer and keys go to this same Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .platformGlass(in: .capsule)
        .frame(maxWidth: 520)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("session.thisMacBanner")
    }
}
#endif
