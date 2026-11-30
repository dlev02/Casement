import SwiftUI

/// "Get Casement Host" with a Share button beside it, so the download link can go straight to the
/// computer by AirDrop, Messages or Mail.
struct GetHostLink: View {
    var body: some View {
        // Side by side where they fit; one above the other at large text sizes.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) { links }
            VStack(alignment: .leading, spacing: 10) { links }
        }
        .font(.subheadline)
    }

    @ViewBuilder private var links: some View {
        Link(destination: AppInfo.hostDownloadURL) {
            Label("Get Casement Host", systemImage: "arrow.up.right")
                .labelStyle(.titleAndIcon)
        }
        ShareLink(item: AppInfo.hostDownloadURL) {
            Label("Send Link", systemImage: "square.and.arrow.up")
                .labelStyle(.titleAndIcon)
        }
        .accessibilityLabel("Send the Casement Host link")
    }
}

extension View {
    /// While this screen is up, offers Casement Host's download page through Handoff, so a Mac
    /// signed in to the same iCloud account shows it in its Dock. Resigned when the screen goes.
    func offersHostDownloadThroughHandoff(_ isActive: Bool = true) -> some View {
        #if os(iOS)
        userActivity(NSUserActivityTypeBrowsingWeb, isActive: isActive) { activity in
            activity.webpageURL = AppInfo.hostDownloadURL
            activity.title = "Casement Host"
            activity.isEligibleForHandoff = true
            activity.isEligibleForSearch = false
        }
        #else
        self
        #endif
    }
}

/// This device and a computer with dots travelling between them and soft rings spreading from
/// the device: shown while Casement looks for computers or checks them. Still under Reduce
/// Motion; one element for VoiceOver.
struct ComputerSearchAnimation: View {
    var computerSymbol = "desktopcomputer"
    var accessibilityText: LocalizedStringKey = "Looking for computers"
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { context in
            scene(at: reduceMotion ? nil : context.date.timeIntervalSinceReferenceDate)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(accessibilityText))
    }

    private func scene(at time: Double?) -> some View {
        HStack(spacing: 16) {
            ZStack {
                ForEach(0..<3, id: \.self) { ring in
                    let progress = time.map { ($0 / 2.4 + Double(ring) / 3).truncatingRemainder(dividingBy: 1) } ?? 0.45
                    Circle()
                        .stroke(Color.accentColor.opacity((time == nil && ring > 0) ? 0 : 0.4 * (1 - progress)), lineWidth: 1.5)
                        .scaleEffect(1 + progress * 0.85)
                }
                Circle().fill(Color.accentColor.opacity(0.14))
                Image(systemName: LocalDevice.symbol)
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(Color.accentColor)
            }
            .frame(width: 56, height: 56)

            HStack(spacing: 7) {
                ForEach(0..<5, id: \.self) { dot in
                    Circle()
                        .fill(Color.accentColor.opacity(0.22 + 0.78 * glow(dot: dot, time: time)))
                        .frame(width: 7, height: 7)
                }
            }

            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.accentColor.opacity(0.14))
                .frame(width: 56, height: 56)
                .overlay {
                    Image(systemName: computerSymbol)
                        .font(.system(size: 26, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                }
        }
        .padding(.horizontal, 20) // room for the rings
        .padding(.vertical, 14)
    }

    /// A pulse travelling from the device to the computer, once every 1.6 s.
    private func glow(dot: Int, time: Double?) -> Double {
        guard let time else { return Double(dot) / 4 * 0.6 }
        let position = (time / 1.6).truncatingRemainder(dividingBy: 1) * 7 - 1
        return max(0, 1 - abs(Double(dot) - position) / 1.5)
    }
}
