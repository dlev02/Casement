import AppIntents
import SwiftUI
import UIKit
import WidgetKit

/// A Home Screen widget launching pinned Mac apps straight into Casement's native App Mode
/// via `vantage://app/<pinUUID>`.
struct PinnedAppWidget: Widget {
    let kind = PinnedAppsCatalog.widgetKind

    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: kind, intent: SelectPinnedAppIntent.self, provider: PinnedAppProvider()) { entry in
            PinnedAppWidgetView(selected: entry.selected, pins: entry.pins, removed: entry.removed)
        }
        .configurationDisplayName("Pinned Mac Apps")
        .description("Launch a pinned Mac app straight into App Mode.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct SelectPinnedAppIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Choose Pinned App"
    static let description = IntentDescription("Which pinned Mac app the small widget opens.")

    @Parameter(title: "Pinned App")
    var app: PinnedMacAppEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Open \(\.$app)")
    }
}

struct PinnedAppEntry: TimelineEntry {
    let date: Date
    let selected: PinnedMacApp?
    let pins: [PinnedMacApp]
    var removed = false
}

struct PinnedAppProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> PinnedAppEntry {
        let sample = PinnedMacApp(deviceID: UUID(), deviceName: "Studio Mac", bundleID: "com.apple.Safari", appName: "Safari")
        return PinnedAppEntry(date: .now, selected: sample, pins: [sample])
    }

    func snapshot(for configuration: SelectPinnedAppIntent, in context: Context) async -> PinnedAppEntry {
        context.isPreview ? placeholder(in: context) : entry(for: configuration)
    }

    func timeline(for configuration: SelectPinnedAppIntent, in context: Context) async -> Timeline<PinnedAppEntry> {
        Timeline(entries: [entry(for: configuration)], policy: .never)
    }

    private func entry(for configuration: SelectPinnedAppIntent) -> PinnedAppEntry {
        let pins = PinnedAppsCatalog.load()
        if let chosen = configuration.app {
            guard let match = pins.first(where: { $0.id == chosen.id }) else {
                return PinnedAppEntry(date: .now, selected: nil, pins: pins, removed: true)
            }
            return PinnedAppEntry(date: .now, selected: match, pins: pins)
        }
        return PinnedAppEntry(date: .now, selected: pins.first, pins: pins)
    }
}

private struct PinnedAppWidgetView: View {
    let selected: PinnedMacApp?
    let pins: [PinnedMacApp]
    let removed: Bool
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            if family == .systemMedium {
                medium
            } else if removed {
                emptyState(title: "App unpinned", subtitle: "Edit widget to pick another")
            } else if let selected {
                small(selected)
            } else {
                emptyState(title: "No pinned apps", subtitle: "Pin a Mac app in Casement")
            }
        }
        .containerBackground(for: .widget) {
            LinearGradient(colors: [Color(red: 0.08, green: 0.09, blue: 0.16), Color(red: 0.03, green: 0.04, blue: 0.08)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        }
    }

    private func small(_ pin: PinnedMacApp) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            icon(for: pin.id, size: 46)
            Spacer(minLength: 8)
            Text(pin.appName)
                .font(.headline)
                .foregroundStyle(.white)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
            Text(pin.deviceName)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.7))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .widgetURL(PinnedAppsCatalog.appURL(for: pin.id))
    }

    @ViewBuilder private var medium: some View {
        if pins.isEmpty {
            emptyState(title: "No pinned apps", subtitle: "Pin a Mac app in Casement")
        } else {
            let shown = Array(pins.prefix(4))
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                ForEach(shown) { pin in
                    Link(destination: PinnedAppsCatalog.appURL(for: pin.id)) {
                        HStack(spacing: 8) {
                            icon(for: pin.id, size: 32)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(pin.appName)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                Text(pin.deviceName)
                                    .font(.caption2)
                                    .foregroundStyle(.white.opacity(0.68))
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(8)
                        .background(.white.opacity(0.1), in: .rect(cornerRadius: 12, style: .continuous))
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func emptyState(title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: "app.dashed")
                .font(.title2)
                .foregroundStyle(.white.opacity(0.7))
            Spacer(minLength: 6)
            Text(title)
                .font(.headline)
                .foregroundStyle(.white)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.7))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .widgetURL(URL(string: "vantage://")!)
    }

    @ViewBuilder private func icon(for pinID: UUID, size: CGFloat) -> some View {
        if let data = PinnedAppsCatalog.loadIconPNG(for: pinID), let image = UIImage(data: data) {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .clipShape(.rect(cornerRadius: size * 0.22, style: .continuous))
        } else {
            RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                .fill(.white.opacity(0.18))
                .frame(width: size, height: size)
                .overlay {
                    Image(systemName: "app.fill")
                        .font(.system(size: size * 0.5))
                        .foregroundStyle(.white)
                }
        }
    }
}
