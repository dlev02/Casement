import SwiftUI
import VantageCore

/// The pieces a computer's row and card are built from (`DeviceRow`, `DeviceCard`): the picture
/// or glyph with the status as a dot on its corner, the name with how it's reached as a small
/// glyph, and what the computer is, with words only when something needs doing. The address,
/// when it last connected and a chevron stay off the card: they're in Info.

extension ConnectionHistory.Route {
    /// The small glyph after the name.
    var symbol: String {
        switch self {
        case .tailscale: "point.3.connected.trianglepath.dotted"
        case .localNetwork: "wifi"
        case .privateAddress: "network"
        }
    }

    /// `spoken`, or "on This Mac" for a DEBUG test host on loopback, as Info and the session panel name it.
    func spoken(for device: SavedDevice) -> String {
        if let name = Self.testHostName(device.host) ?? device.privateAddress.flatMap(Self.testHostName) { return "on \(name)" }
        return spoken
    }

    /// What VoiceOver hears after the status, and the glyph's tooltip.
    var spoken: String {
        switch self {
        case .tailscale: "over Tailscale"
        case .localNetwork: "over the local network"
        case .privateAddress: "at its private address"
        }
    }
}

extension HostAvailability {
    /// The dot on the picture's corner; none while a first check hasn't come back.
    var dotTint: Color? {
        switch self {
        case .checking: nil
        case .unavailable: Color.secondary
        default: tint
        }
    }

    /// The words after what the computer is, only when there's something to do.
    var actionWords: String? {
        switch self {
        case .pairingRequired: "Needs pairing"
        case .needsPermission: "Needs permission"
        case .incompatible: "Update Casement Host"
        case .identityChanged: "Identity changed"
        case .checking, .ready, .online, .unavailable: nil
        }
    }
}

/// The colour a card or row sits on, for the ring that sets the status dot off from a picture.
extension Color {
    static var computerCardBackground: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemGroupedBackground)
        #elseif os(macOS)
        Color(nsColor: .controlBackgroundColor)
        #else
        Color.clear
        #endif
    }
}

/// A 10 pt dot with a 2 pt ring of the card's own colour, on the picture's corner.
struct StatusDot: View {
    let tint: Color
    var size: CGFloat = 10

    var body: some View {
        Circle()
            .fill(tint)
            .frame(width: size, height: size)
            .padding(2)
            .background(Color.computerCardBackground, in: .circle)
            .accessibilityHidden(true)
    }
}

/// The last screen (when the list shows pictures) or the platform's tile, dimmed while the
/// computer can't be reached, with the status dot on its bottom-trailing corner.
struct DeviceThumbnail: View {
    let device: SavedDevice
    let showsPicture: Bool
    let status: HostAvailability?
    /// The status is from an earlier check and a new one hasn't come back yet.
    var isStale = false
    var tileSize: CGFloat = 44
    var pictureCornerRadius: CGFloat = 9
    var glyphSize: CGFloat = 19

    var body: some View {
        Group {
            if showsPicture {
                LastScreenThumbnail(device: device, cornerRadius: pictureCornerRadius, glyphSize: glyphSize)
            } else {
                DeviceIconTile(os: device.os, size: tileSize)
            }
        }
        .opacity(status == .unavailable ? 0.5 : 1)
        .overlay(alignment: .bottomTrailing) {
            if let tint = status?.dotTint {
                StatusDot(tint: tint)
                    .opacity(isStale ? 0.5 : 1)
                    .offset(x: showsPicture ? -4 : 4, y: showsPicture ? -4 : 4)
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .animation(.smooth(duration: 0.25), value: status)
    }
}

/// The name, then how it was last reached as a small secondary glyph. Cards give it two lines, so
/// a long name wraps between words; rows keep one.
struct DeviceNameLine: View {
    let device: SavedDevice
    var font: Font = .body.weight(.semibold)
    var maxLines = 1
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let wraps = dynamicTypeSize.isAccessibilitySize || maxLines > 1
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(device.name)
                .font(font)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : maxLines)
                .fixedSize(horizontal: false, vertical: wraps)
            if let route = ConnectionHistory.lastRoute(for: device.id) {
                Image(systemName: route.symbol)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                    .help(route.spoken(for: device))
                    // The route is in the card's spoken label. Where the glyph still surfaces (the
                    // grid card's tree listed it), it says the route, not the symbol's name
                    // ("Network Nodes Connected By Lines").
                    .accessibilityLabel(route.spoken(for: device))
                    .accessibilityHidden(true)
            }
        }
    }
}

/// What the computer is ("MacBook Pro (14-inch)", else "Mac" or "PC"), then, in the status
/// colour, what needs doing. Where that doesn't fit on one line (a narrow card) it drops the
/// size ("MacBook Pro"), then the model, so the words that need doing always show.
struct DeviceKindLine: View {
    let device: SavedDevice
    let status: HostAvailability?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            if device.isNamedForItsKind {
                // "MacBook Pro" named "MacBook Pro": the name says it, so only what needs doing.
                if let words { Text(words).foregroundStyle(status?.tint ?? .secondary).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1) }
            } else if dynamicTypeSize.isAccessibilitySize {
                line(device.kindName, wraps: true)
            } else {
                ViewThatFits(in: .horizontal) {
                    line(device.kindName, wraps: false)
                    if family != device.kindName { line(family, wraps: false) }
                    if let words { Text(words).foregroundStyle(status?.tint ?? .secondary).lineLimit(1) }
                    Text(family).foregroundStyle(.secondary).lineLimit(1) // truncates as a last resort
                }
            }
        }
        .font(.subheadline)
    }

    private var words: String? { status?.actionWords }

    /// "MacBook Pro (14-inch)" → "MacBook Pro".
    private var family: String {
        let kind = device.kindName
        guard let open = kind.range(of: " (") else { return kind }
        return String(kind[..<open.lowerBound])
    }

    private func line(_ kind: String, wraps: Bool) -> some View {
        var text = AttributedString(kind)
        text.foregroundColor = .secondary
        if let words, let status {
            var tail = AttributedString(" · \(words)")
            tail.foregroundColor = status.tint
            text += tail
        }
        return Text(text)
            .lineLimit(wraps ? nil : 1)
            .fixedSize(horizontal: !wraps, vertical: wraps)
    }
}

extension SavedDevice {
    /// The name is what the computer is ("MacBook Pro", "Mac mini (M4)", "PC"), so the card's
    /// second line would only repeat it.
    var isNamedForItsKind: Bool {
        let name = self.name.trimmingCharacters(in: .whitespaces)
        let kind = kindName
        let family = kind.range(of: " (").map { String(kind[..<$0.lowerBound]) } ?? kind
        return name.caseInsensitiveCompare(kind) == .orderedSame || name.caseInsensitiveCompare(family) == .orderedSame
    }
}

enum DeviceAccessibility {
    /// "My Mac, Mac Studio (2023), Available, over Tailscale": the name and state, never the address.
    static func label(_ device: SavedDevice, status: HostAvailability?) -> String {
        var parts = device.isNamedForItsKind ? [device.name] : [device.name, device.kindName]
        if let status, status != .checking { parts.append(status.actionWords ?? status.label) }
        if let route = ConnectionHistory.lastRoute(for: device.id) { parts.append(route.spoken(for: device)) }
        return parts.joined(separator: ", ")
    }
}

/// The grid's last tile: the same two choices as the toolbar's +. A button with a popover (a
/// dialog on a compact width), not a `Menu`: on iPadOS 26 a menu's Liquid Glass morph turned the
/// big dashed tile into a dark circle floating under its items.
struct AddComputerTile: View {
    let actions: DeviceActions
    let showsPicture: Bool
    @State private var showsOptions = false
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    var body: some View {
        Button { showsOptions = true } label: {
            VStack(spacing: 10) {
                Image(systemName: "plus")
                    .font(.title2.weight(.semibold))
                Text("Add Computer")
                    .font(.subheadline.weight(.semibold))
                    .multilineTextAlignment(.center)
            }
            .foregroundStyle(.tint)
            .frame(maxWidth: .infinity, minHeight: showsPicture ? 150 : 120, maxHeight: .infinity)
            .contentShape(.rect(cornerRadius: 20))
            .overlay {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(.tint.opacity(0.45), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("deviceList.addTile")
        .modifier(AddComputerOptions(isPresented: $showsOptions, asDialog: usesDialog, actions: actions))
    }

    private var usesDialog: Bool {
        #if os(iOS)
        horizontalSizeClass == .compact
        #else
        false
        #endif
    }
}

/// Add from Tailscale… and Add Manually…, as a popover from the tile or a dialog on a phone.
private struct AddComputerOptions: ViewModifier {
    @Binding var isPresented: Bool
    let asDialog: Bool
    let actions: DeviceActions

    func body(content: Content) -> some View {
        if asDialog {
            content.confirmationDialog("Add Computer", isPresented: $isPresented) {
                Button("Add from Tailscale…") { actions.showTailscaleDevices = true }
                Button("Add Manually…") { actions.showAddDevice = true }
                Button("Cancel", role: .cancel) {}
            }
        } else {
            content.popover(isPresented: $isPresented, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 0) {
                    row("Add from Tailscale…", symbol: "network") { actions.showTailscaleDevices = true }
                    Divider().padding(.leading, 48)
                    row("Add Manually…", symbol: "keyboard") { actions.showAddDevice = true }
                }
                .padding(.vertical, 6)
                .frame(minWidth: 260)
                .presentationCompactAdaptation(.popover)
            }
        }
    }

    /// A menu-like row: the popover closes first, then the sheet opens.
    private func row(_ title: LocalizedStringKey, symbol: String, action: @escaping () -> Void) -> some View {
        Button {
            isPresented = false
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350)) // a sheet can't open while the popover is leaving
                action()
            }
        } label: {
            Label {
                Text(title)
            } icon: {
                Image(systemName: symbol).foregroundStyle(.tint).frame(width: 24)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

/// A 56 pt round button with its title under it, for a computer's page (Info).
struct RoundActionButton: View {
    let title: String
    let symbol: String
    var isProminent = false
    var isBusy = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            RoundActionLabel(title: title, symbol: symbol, isProminent: isProminent, isBusy: isBusy)
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
        .accessibilityLabel(title)
    }
}

/// The 56 pt circle and caption shared by `RoundActionButton` and round action menus on Info.
struct RoundActionLabel: View {
    let title: String
    let symbol: String
    var isProminent = false
    var isBusy = false

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                Circle()
                    .fill(isProminent ? AnyShapeStyle(.tint) : AnyShapeStyle(.fill.tertiary))
                if isBusy {
                    ProgressView()
                } else {
                    Image(systemName: symbol)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(isProminent ? AnyShapeStyle(.white) : AnyShapeStyle(.tint))
                }
            }
            .frame(width: 56, height: 56)
            Text(title)
                .font(.caption)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .contentShape(.rect)
    }
}

/// A button style chosen at run time.
struct AnyPrimitiveButtonStyle: PrimitiveButtonStyle {
    private let make: (Configuration) -> AnyView
    init<S: PrimitiveButtonStyle>(_ style: S) { make = { AnyView(style.makeBody(configuration: $0)) } }
    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}
