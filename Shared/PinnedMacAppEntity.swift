import AppIntents
import Foundation

/// A pinned Mac app as Siri, Shortcuts, and widget configuration see it.
struct PinnedMacAppEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Pinned Mac App")
    static let defaultQuery = PinnedMacAppQuery()

    let id: UUID
    let appName: String
    let deviceName: String
    let bundleID: String

    init(_ pin: PinnedMacApp) {
        id = pin.id
        appName = pin.appName
        deviceName = pin.deviceName
        bundleID = pin.bundleID
    }

    var displayRepresentation: DisplayRepresentation {
        let image: DisplayRepresentation.Image
        if let iconData = PinnedAppsCatalog.loadIconPNG(for: id) {
            image = .init(data: iconData)
        } else {
            image = .init(systemName: "app.fill")
        }
        return DisplayRepresentation(title: "\(appName)", subtitle: "on \(deviceName)", image: image)
    }
}

struct PinnedMacAppQuery: EntityQuery, EntityStringQuery {
    func entities(for identifiers: [UUID]) async throws -> [PinnedMacAppEntity] {
        let wanted = Set(identifiers)
        return PinnedAppsCatalog.load().filter { wanted.contains($0.id) }.map(PinnedMacAppEntity.init)
    }

    func suggestedEntities() async throws -> [PinnedMacAppEntity] {
        PinnedAppsCatalog.load().map(PinnedMacAppEntity.init)
    }

    func entities(matching string: String) async throws -> [PinnedMacAppEntity] {
        PinnedAppsCatalog.load()
            .filter {
                $0.appName.localizedCaseInsensitiveContains(string)
                    || $0.deviceName.localizedCaseInsensitiveContains(string)
            }
            .map(PinnedMacAppEntity.init)
    }

    func defaultResult() async -> PinnedMacAppEntity? {
        PinnedAppsCatalog.load().first.map(PinnedMacAppEntity.init)
    }
}
