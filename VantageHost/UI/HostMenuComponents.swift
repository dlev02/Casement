import SwiftUI
import VantageCore

// The menu speaks System Settings' language: a hero at the top (the device, its name, one line
// of status), one prominent button, then inset grouped sections whose rows carry a coloured
// rounded-square icon, a title, and a value or chevron at the trailing edge.

enum MenuMetrics {
    static let sectionRadius: CGFloat = 12
    static let rowHeight: CGFloat = 36
    static let iconSize: CGFloat = 22
}

/// An inset grouped section: an optional small title above a rounded box of rows divided by
/// hairlines that start where the text does.
struct GroupedSection<Content: View>: View {
    var title: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 10)
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(spacing: 0) {
                Group(subviews: content) { rows in
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        if index > 0 {
                            Divider().padding(.leading, 10 + MenuMetrics.iconSize + 10)
                        }
                        row
                    }
                }
            }
            .background(.quinary, in: .rect(cornerRadius: MenuMetrics.sectionRadius))
            .clipShape(.rect(cornerRadius: MenuMetrics.sectionRadius))
        }
    }
}

/// System Settings' icon: a white glyph on a coloured rounded square.
struct SettingsIcon: View {
    let symbol: String
    let color: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: MenuMetrics.iconSize, height: MenuMetrics.iconSize)
            .background(color.gradient, in: .rect(cornerRadius: 6, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// A row: icon, title (and an optional line under it), then a value and/or chevron. When the title
/// doesn't fit beside its value or action, that moves under the text and the title wraps.
struct SettingsRow<Trailing: View>: View {
    let title: String
    var subtitle: String?
    let symbol: String
    let color: Color
    var chevron = false
    @ViewBuilder var trailing: Trailing

    init(_ title: String, subtitle: String? = nil, symbol: String, color: Color, chevron: Bool = false,
         @ViewBuilder trailing: () -> Trailing = { EmptyView() }) {
        self.title = title
        self.subtitle = subtitle
        self.symbol = symbol
        self.color = color
        self.chevron = chevron
        self.trailing = trailing()
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                SettingsIcon(symbol: symbol, color: color)
                // Only the title decides whether the row fits; a long subtitle wraps beside the action.
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).lineLimit(1)
                    subtitleText.frame(idealWidth: 0, maxWidth: .infinity, alignment: .leading)
                }
                .layoutPriority(1)
                Spacer(minLength: 8)
                trailingContent
                chevronGlyph
            }
            HStack(alignment: .top, spacing: 10) {
                SettingsIcon(symbol: symbol, color: color)
                VStack(alignment: .trailing, spacing: 6) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title).fixedSize(horizontal: false, vertical: true)
                        subtitleText
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    trailingContent
                }
                chevronGlyph
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(minHeight: MenuMetrics.rowHeight)
        .contentShape(.rect)
    }

    @ViewBuilder
    private var subtitleText: some View {
        if let subtitle {
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var trailingContent: some View {
        trailing
            .foregroundStyle(.secondary)
            .fixedSize()
    }

    @ViewBuilder
    private var chevronGlyph: some View {
        if chevron {
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
    }
}

/// A row that's a button: it lights up under the pointer, inside its section's rounded box.
struct SettingsRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        RowBody(configuration: configuration)
    }

    private struct RowBody: View {
        let configuration: Configuration
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .background(.primary.opacity(isEnabled ? (configuration.isPressed ? 0.1 : hovering ? 0.05 : 0) : 0))
                .opacity(isEnabled ? 1 : 0.45)
                .onHover { hovering = $0 }
        }
    }
}

extension ButtonStyle where Self == SettingsRowButtonStyle {
    static var settingsRow: SettingsRowButtonStyle { SettingsRowButtonStyle() }
}

/// Three dots that run from one device to the other while they're connected.
struct ConnectionDots: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { context in
            let phase = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.2) / 1.2
            HStack(spacing: 5) {
                ForEach(0..<3) { index in
                    let distance = abs(phase * 3 - Double(index) - 0.5)
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 5, height: 5)
                        .opacity(reduceMotion ? 0.8 : max(0.25, 1 - distance * 0.6))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// The action at the end of a row that is itself a button ("Open", "Allow"): a small glass
/// capsule, so the row reads as something to click.
struct RowAction: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .font(.callout.weight(.medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .glassEffect(.regular, in: .capsule)
    }
}

/// "● Connected" at the end of a paired device's row.
struct ConnectedBadge: View {
    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(.green).frame(width: 6, height: 6)
            Text("Connected")
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }
}

/// One device inside the opened Paired Devices row: what it is, when it paired, whether it's
/// connected, and Remove. Remove shows under the pointer and asks once more in place (a red
/// Remove) before revoking, so a stray click in a menu never unpairs anything.
struct PairedDeviceRow: View {
    let client: TrustStore.TrustedClient
    let isConnected: Bool
    let onRemove: () -> Void
    @State private var hovering = false
    @State private var confirming = false

    var body: some View {
        HStack(spacing: 10) {
            // A plain glyph, not a coloured square: these sit under Paired Devices.
            Image(systemName: client.symbol)
                .font(.system(size: 14))
                .foregroundStyle(isConnected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                .frame(width: MenuMetrics.iconSize)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(client.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("Paired \(client.addedAt, format: .relative(presentation: .named))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if confirming {
                Button("Remove", role: .destructive, action: onRemove)
                    .buttonStyle(.glassProminent)
                    .tint(.red)
                    .controlSize(.small)
                    .help("\(client.name) won't be able to connect until it pairs again")
            } else if hovering {
                Button { confirming = true } label: {
                    Image(systemName: "minus.circle.fill")
                        .font(.body)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Remove \(client.name)")
            } else if isConnected {
                ConnectedBadge()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(minHeight: MenuMetrics.rowHeight)
        .contentShape(.rect)
        .onHover { inside in
            hovering = inside
            if !inside { confirming = false }
        }
        .contextMenu {
            Button("Remove \(client.name)", role: .destructive, action: onRemove)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(isConnected ? "Connected" : "")
        .accessibilityAction(named: "Remove", onRemove)
    }
}

/// Where Casement Host stands, in one line with the state word coloured ("Ready for
/// connections"): the menu's hero and the header of Settings › General say it the same way.
@MainActor
struct HostStatusSummary {
    enum Readiness { case ready, connected, offline, off, error }

    let controller: HostController

    var readiness: Readiness {
        switch controller.status {
        case .error: .error
        case .idle: .off
        // A session counts once it has signed in, so an availability check never flashes it.
        case .listening, .connected:
            !controller.connectedDevices.isEmpty ? .connected : controller.tailscaleRunning ? .ready : .offline
        }
    }

    var tint: Color {
        switch readiness {
        case .ready: .green
        case .connected: .accentColor
        case .offline: .orange
        case .off: .secondary
        case .error: .red
        }
    }

    /// One plain line in one style. Twice a line with the status word in its own colour (a Text
    /// inside a Text, then an attributed string) was drawn as "ConnectedConnected" on Macs in
    /// the field, so the colour stays with the picture beside it and only trouble tints the words.
    var line: Text {
        switch readiness {
        case .ready: Text("Ready for connections")
        case .connected:
            controller.connectedDevices.count == 1
                ? Text("Connected to \(controller.connectedDevices[0].name)")
                : Text("Connected to \(controller.connectedDevices.count) devices")
        case .offline: Text("Offline until Tailscale is running").foregroundStyle(tint)
        case .off: Text("Not accepting connections")
        case .error: Text("Can't accept connections").foregroundStyle(tint)
        }
    }
}

/// A connected device in the menu's Devices section: what it is, its live frame and bit rates
/// (while the menu is open), Send Files when it has a file channel, and Disconnect, always in
/// view: being in this list already says it's connected, and ending a session from the Mac is
/// the one thing someone walking up to it needs to find.
struct ConnectedDeviceRow: View {
    let device: ConnectedDevice
    let stats: HostSessionStats?
    /// Whether `stats` has been looked for yet (nil before then isn't "no picture").
    let sampled: Bool
    /// Send File to this device, when it has a file channel.
    let onSendFile: (() -> Void)?
    let onDisconnect: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            SettingsIcon(symbol: device.symbol, color: .accentColor)
            VStack(alignment: .leading, spacing: 1) {
                Text(device.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(sampled ? LiveSessionText.rates(stats) : String(localized: "Measuring…"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .contentTransition(.numericText())
            }
            .layoutPriority(1)
            Spacer(minLength: 8)
            if let onSendFile {
                Button(action: onSendFile) {
                    Image(systemName: "arrow.up.doc")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Send Files to \(device.name)…")
                .accessibilityLabel("Send Files to \(device.name)")
            }
            Button("Disconnect", action: onDisconnect)
                .buttonStyle(.glass)
                .controlSize(.small)
                .help("End \(device.name)'s session now")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(minHeight: MenuMetrics.rowHeight)
        .contextMenu {
            if let onSendFile { Button("Send Files to \(device.name)…", action: onSendFile) }
            Button("Disconnect \(device.name)", role: .destructive, action: onDisconnect)
        }
    }
}

/// The facts of a live session under its device's row: how the device reaches this Mac, the
/// display it sees, and the video. Lined up with the row titles above.
struct LiveSessionDetails: View {
    let route: RouteName
    let stats: HostSessionStats?

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 3) {
            GridRow {
                label("Connection")
                Label {
                    Text(LiveSessionText.route(route))
                } icon: {
                    Image(systemName: "lock.fill").font(.caption2)
                }
                .labelStyle(.titleAndIcon)
                .help("End-to-end encrypted")
            }
            if let stats {
                GridRow {
                    label("Display")
                    Text(LiveSessionText.display(stats.display))
                }
                GridRow {
                    label("Video")
                    Text(LiveSessionText.video(stats))
                }
            }
        }
        .font(.caption)
        .monospacedDigit()
        .padding(.leading, 10 + MenuMetrics.iconSize + 10)
        .padding(.trailing, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func label(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).gridColumnAlignment(.leading)
    }
}

/// The words and numbers of a live session, shared by the menu's rows.
enum LiveSessionText {
    /// "60 fps · 12.4 Mbps"; "Screen still" when nothing moved; "Measuring…" before two samples;
    /// "No picture right now" while nothing streams (the display asleep, capture restarting).
    static func rates(_ stats: HostSessionStats?) -> String {
        guard let stats else { return String(localized: "No picture right now") }
        guard let fps = stats.framesPerSecond, let kbps = stats.kilobitsPerSecond else { return String(localized: "Measuring…") }
        if fps < 0.5 { return String(localized: "Screen still") }
        return "\(Int(fps.rounded())) fps · \(bitRate(kbps))"
    }

    static func bitRate(_ kbps: Double) -> String {
        // Mbps and kbps, as the device's Connection details write them.
        kbps >= 1000 ? "\((kbps / 1000).formatted(.number.precision(.fractionLength(1)))) Mbps" : "\(Int(kbps.rounded())) kbps"
    }

    /// Every route is encrypted: Tailscale by WireGuard, the rest by Casement.
    static func route(_ route: RouteName) -> String {
        String(localized: "\(route.text) · Encrypted")
    }

    /// "2732 × 2048 · Fitted" for a display made for the device, else its size and name.
    static func display(_ display: DisplayInfo) -> String {
        let size = "\(display.pixelWidth) × \(display.pixelHeight)"
        if display.isVirtual { return String(localized: "\(size) · Fitted") }
        return display.name.isEmpty ? size : "\(size) · \(display.name)"
    }

    static func video(_ stats: HostSessionStats) -> String {
        let codec = stats.codec == .hevc ? "HEVC" : "H.264"
        return "\(codec) · \(quality(stats.quality))"
    }

    /// The device's names for the quality presets (Casement's control strip says the same).
    static func quality(_ preset: QualityPreset) -> String {
        switch preset {
        case .motion: String(localized: "Fluid")
        case .auto: String(localized: "Balanced")
        case .text: String(localized: "Sharp Text")
        case .maximum: String(localized: "Maximum")
        }
    }
}
