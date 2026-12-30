import Foundation
import Network
import VantageCore

/// Accepts a plain host or pasted host:port without treating the port as part of a DNS name.
struct ConnectionAddress: Equatable {
    let host: String
    let port: UInt16

    init(host input: String, port portInput: String) throws {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: { $0.isWhitespace || "/?#@%".contains($0) }) else {
            throw AddressError.invalidHost
        }
        var host = text
        var port = portInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("[") {
            guard let end = text.firstIndex(of: "]") else { throw AddressError.invalidHost }
            host = String(text[text.index(after: text.startIndex)..<end])
            guard IPv6Address(host) != nil else { throw AddressError.invalidHost }
            let suffix = text[text.index(after: end)...]
            if !suffix.isEmpty {
                guard suffix.hasPrefix(":") else { throw AddressError.invalidHost }
                port = String(suffix.dropFirst())
            }
        } else if text.filter({ $0 == ":" }).count == 1 {
            let parts = text.split(separator: ":", omittingEmptySubsequences: false)
            host = String(parts[0])
            port = String(parts[1])
        } else if text.contains(":") {
            guard IPv6Address(text) != nil else { throw AddressError.invalidHost }
        }
        guard !host.isEmpty, !host.contains("["), !host.contains("]") else { throw AddressError.invalidHost }
        guard !port.isEmpty, port.allSatisfy({ $0.isASCII && $0.isNumber }),
              let number = UInt16(port), number > 0 else { throw AddressError.invalidPort }
        self.host = host
        self.port = number
    }

    /// Why `text` can't be a private address, or nil when it can (a VPN or home-network IP, or a
    /// name that isn't Tailscale's, which is checked once it resolves).
    static func privateAddressProblem(_ text: String, port: UInt16) -> String? {
        guard let address = try? ConnectionAddress(host: text, port: String(port)) else {
            return "Enter an IP address or name, optionally followed by :port."
        }
        let host = NWEndpoint.Host(address.host)
        if VantageNetwork.isTailscaleAddress(host) { return "That's a Tailscale address. Put it in Tailscale Address." }
        if VantageNetwork.addressBytes(of: host) != nil, !VantageNetwork.isLocalNetworkAddress(host) {
            #if DEBUG
            if VantageNetwork.isLoopback(host) { return nil } // a test host on this machine
            #endif
            return "That address is on the internet. Use your VPN's address."
        }
        return nil
    }

    enum AddressError: LocalizedError {
        case invalidHost, invalidPort
        var errorDescription: String? {
            switch self {
            case .invalidHost: "Enter a Tailscale name or IP address, optionally followed by :port."
            case .invalidPort: "Enter a port between 1 and 65535. Casement normally uses 47820."
            }
        }
    }
}

/// A host the user can connect to. Discovered via Tailscale or entered manually.
struct SavedDevice: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var name: String
    /// MagicDNS name or Tailscale IP.
    var host: String
    var port: UInt16
    var os: String
    var lastConnected: Date?
    var connectionCount: Int
    var preferredCodec: VideoCodec?
    /// Content follows the fingers. Until the person sets it (`naturalScrollChosen`), each
    /// connection copies the computer's own setting (`HostCapabilities.naturalScroll`).
    var naturalScroll: Bool
    /// The person set Natural Scrolling for this computer, so what the computer reports no longer
    /// changes it. Optional so devices saved by earlier builds decode; nil means not set.
    var naturalScrollChosen: Bool?
    /// Fit the computer's display to this device: a virtual display on a Mac, the
    /// display mode and scale on a PC. Optional so devices saved by earlier builds still decode.
    /// Read it through `fitsDisplay(on:)`: until the person chooses (`fitDisplayChosen`), every
    /// computer fits, whatever an earlier build wrote here.
    var useVirtualDisplay: Bool?
    /// The person set Fit Display / Virtual Display for this computer (Edit Computer, the session
    /// menu, the Mac's device pane). Earlier builds wrote `useVirtualDisplay = false` on every
    /// save without anyone choosing, so only this says the value is a choice. Nil means not set;
    /// an older build that re-saves the entry drops it, which only brings back the default.
    var fitDisplayChosen: Bool?
    /// When this entry last changed, so two devices syncing through iCloud can agree on the
    /// newer copy. Optional so devices saved by earlier builds still decode.
    var updatedAt: Date?
    /// The Mac's address on its home network (e.g. 192.168.1.20). At the login window Tailscale
    /// isn't running on the Mac yet, so logging in with Screen Sharing has to go through a Tailscale
    /// subnet router to this address instead. Optional so devices saved by earlier builds decode.
    var homeAddress: String?
    /// This Mac's own session controls. Nil uses the default from Settings → Controls. Optional
    /// so devices saved by earlier builds decode; syncs with the rest of the entry.
    var controlStrip: ControlStripLayout?
    /// Play this Mac's sound on this device when a session starts (the strip's Mac Audio
    /// toggle). Read it through `playsAudio`: it counts only once `playMacAudioChosen` says so.
    var playMacAudio: Bool?
    /// The person set the computer's sound for this computer (Edit Computer, the session panel, the
    /// Mac's device pane), so `playMacAudio` is their choice. Earlier builds never recorded that;
    /// nil means not set, and an older build that re-saves the entry only brings back the default.
    var playMacAudioChosen: Bool?
    /// Black out the computer's own screen while connected (nil = off).
    var curtain: Bool?
    /// Fill Windows: each window brought forward on the Mac fills its screen while this device is
    /// connected (iPhone and iPad; nil = off). Syncs with the rest of the entry.
    var fillWindows: Bool?
    /// Fluid, Balanced or Sharp Text (`QualityPreset`); nil is Balanced. Optional so devices saved
    /// by earlier builds decode; syncs with the rest of the entry.
    var quality: QualityPreset?
    /// How much fits on the computer's display while it is fitted to this device (the session
    /// panel's Display Size); nil is Default. Read it through `displaySizePosition`: between two
    /// named sizes this is the nearer one, for earlier builds, which know only these names and
    /// couldn't read the list with any other value in it. Optional so devices saved by earlier
    /// builds decode; syncs with the rest of the entry.
    var displaySize: DisplaySize?
    /// Display Size between two named sizes, as its place on the slider (`DisplaySize.position`);
    /// nil at a named one. An earlier build that re-saves the entry drops it, which leaves the
    /// nearer name.
    var displaySizeBetween: Double?
    /// On a PC, the keyboard's ⌘ presses Ctrl (and Control the Windows key), so ⌘C copies as it
    /// does on a Mac (`KeyRemap`). Nil means on for a PC; a Mac ignores it. Optional so devices
    /// saved by earlier builds decode.
    var commandSendsControl: Bool?
    /// On a Mac, ⌥Tab and ⌥Space on this device's keyboard send ⌘Tab and ⌘Space, which iPadOS
    /// keeps for itself (`KeyRemap.optionTabSendsCommand`). Nil means off; a PC ignores it.
    /// Optional so devices saved by earlier builds decode.
    var optionTabSendsCommand: Bool?
    /// The host's Ed25519 public key as verified on the first connection (the pairing). Every
    /// later connection must present the same key, or Casement refuses to sign in. Optional so
    /// devices saved by earlier builds decode; nil until the first connection with a host that
    /// proves its identity. Syncs with the entry.
    var hostPublicKey: Data?
    /// Where Casement Host answers without Tailscale: the computer's address on the person's own
    /// VPN (WireGuard, ZeroTier, a work VPN) or home network, an IP or name with an optional
    /// `:port` (the computer's port otherwise). Tried after the Bonjour route and before Tailscale,
    /// always with Casement's own encryption and only against `hostPublicKey`, so it does nothing
    /// until this device has paired. Not `homeAddress`, which is where Screen Sharing answers at the
    /// login window. Optional so devices saved by earlier builds decode; syncs with the entry.
    var privateAddress: String?
    /// What the computer is, as its Casement Host last said ("MacBook Pro (14-inch, Nov 2023)",
    /// `AuthResult.hostModel`). Nil until a host that sends it has answered, and from a PC for
    /// now; cards then say "Mac" or "PC". Optional so earlier builds decode; syncs with the entry.
    var model: String?
    /// What the computer's card, row and Info page show in the picture's place
    /// (`ComputerCover`). Nil is the last screen, as before covers existed. Optional so earlier
    /// builds' entries decode; syncs with the entry, though a photo itself stays on the device
    /// that chose it (`ComputerCoverStore`).
    var cover: ComputerCover?
    /// Per-computer Tracking Speed override (0.5…3.0). Nil uses Settings → Controls → Tracking Speed.
    var trackpadSensitivity: Double?
    /// Per-computer Scrolling Speed override (0.5…2.0). Nil uses Settings → Controls → Scrolling Speed.
    var scrollSpeed: Double?

    /// The private address as host and port, nil when none is saved or it doesn't parse.
    var privateEndpoint: ConnectionAddress? {
        guard let privateAddress, !privateAddress.isEmpty else { return nil }
        return try? ConnectionAddress(host: privateAddress, port: String(port))
    }

    /// What the device runs, from `os` (recorded from the host itself once it has answered).
    var platform: HostPlatform { HostPlatform(savedOS: os) }
    /// Changes whenever the saved identity does (learned, forgotten, replaced), so a status checked
    /// against the old one is checked again (the list, Info).
    var identityCheckKey: String { hostPublicKey.map { $0.base64EncodedString() } ?? "none" }
    /// "Mac" or "PC" for this device.
    var hostNoun: HostNoun { HostNoun(platform) }
    /// What the list says the computer is: the model it reported, short enough for one line
    /// ("MacBook Pro (14-inch)"), else "Mac" or "PC". Info shows the whole model.
    var kindName: String { model.map(Self.shortModel) ?? hostNoun.name }

    /// "MacBook Pro (14-inch, Nov 2023)" → "MacBook Pro (14-inch)"; "Mac Studio (2023)" stays.
    nonisolated static func shortModel(_ model: String) -> String {
        guard let open = model.firstIndex(of: "("), let close = model.lastIndex(of: ")"), open < close else { return model }
        let parts = model[model.index(after: open)..<close].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count > 1, let first = parts.first, !first.isEmpty else { return model }
        return "\(model[..<open])(\(first))"
    }
    /// Whether sessions fit the computer's display to this device, for a computer running
    /// `platform` (what the session heard, else what was saved).
    func fitsDisplay(on platform: HostPlatform) -> Bool {
        Self.fitsDisplay(saved: useVirtualDisplay, chosen: fitDisplayChosen, platform: platform)
    }

    /// The person's choice once made; until then every computer fits: a PC's host matches the mode
    /// and Windows scale to the device, a Mac's makes a virtual display of the device's shape.
    nonisolated static func fitsDisplay(saved: Bool?, chosen: Bool?, platform: HostPlatform) -> Bool {
        if chosen == true { return saved == true }
        return true
    }

    /// Whether the computer's sound plays here: the person's choice once made, on until then.
    var playsAudio: Bool { playMacAudioChosen == true ? playMacAudio == true : true }

    /// Display Size as its place on the slider (`DisplaySize.position`), Default until chosen.
    var displaySizePosition: Double {
        get { displaySizeBetween.map { DisplaySize.stop(nearest: $0) } ?? (displaySize ?? .standard).position }
        set {
            let nearest = DisplaySize(position: newValue.rounded()) ?? .standard
            displaySize = nearest == .standard ? nil : nearest
            displaySizeBetween = nearest.position == newValue ? nil : newValue
        }
    }

    /// The keyboard remapping this device's sessions use.
    var keyRemap: KeyRemap {
        KeyRemap.forHost(platform, commandSendsControl: commandSendsControl, optionTabSendsCommand: optionTabSendsCommand)
    }

    init(id: UUID = UUID(), name: String, host: String, port: UInt16 = VantageProtocol.defaultPort, os: String = "macOS", lastConnected: Date? = nil, connectionCount: Int = 0, preferredCodec: VideoCodec? = nil, naturalScroll: Bool = true, naturalScrollChosen: Bool? = nil, useVirtualDisplay: Bool? = nil, updatedAt: Date? = nil, homeAddress: String? = nil, controlStrip: ControlStripLayout? = nil, playMacAudio: Bool? = nil, commandSendsControl: Bool? = nil, optionTabSendsCommand: Bool? = nil, hostPublicKey: Data? = nil, privateAddress: String? = nil, model: String? = nil, cover: ComputerCover? = nil, trackpadSensitivity: Double? = nil, scrollSpeed: Double? = nil) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.os = os
        self.lastConnected = lastConnected
        self.connectionCount = connectionCount
        self.preferredCodec = preferredCodec
        self.naturalScroll = naturalScroll
        self.naturalScrollChosen = naturalScrollChosen
        self.useVirtualDisplay = useVirtualDisplay
        self.updatedAt = updatedAt
        self.homeAddress = homeAddress
        self.controlStrip = controlStrip
        self.playMacAudio = playMacAudio
        self.commandSendsControl = commandSendsControl
        self.optionTabSendsCommand = optionTabSendsCommand
        self.hostPublicKey = hostPublicKey
        self.privateAddress = privateAddress
        self.model = model
        self.cover = cover
        self.trackpadSensitivity = trackpadSensitivity
        self.scrollSpeed = scrollSpeed
    }
}

/// Display Size: the computer's display, fitted to this device, with fewer points (everything
/// larger) or more (more room). The device asks for its own size in points scaled by `factor` and
/// the pixels it shows divided by it, so the picture keeps every pixel of the screen. A phone's
/// own points are under a Mac's 2× floor (560 on the short side), where every factor would land
/// on the floor and look the same, so a phone asks for a short side of its own per size instead.
nonisolated enum DisplaySize: String, Codable, CaseIterable, Identifiable, Sendable {
    case larger
    case standard
    case moreSpace

    var id: String { rawValue }

    var label: String {
        switch self {
        case .larger: String(localized: "Larger Text")
        case .standard: String(localized: "Default")
        case .moreSpace: String(localized: "More Space")
        }
    }

    /// Points asked for, against this device's own.
    var factor: Double {
        switch self {
        case .larger: 0.8
        case .standard: 1
        case .moreSpace: 1.25
        }
    }

    /// This size's place on the Display Size slider: one end, the middle or the other end.
    var position: Double {
        switch self {
        case .larger: -1
        case .standard: 0
        case .moreSpace: 1
        }
    }

    /// The size exactly at `position`; nil between two of them.
    init?(position: Double) {
        guard let size = Self.allCases.first(where: { $0.position == position }) else { return nil }
        self = size
    }

    /// The slider's steps from one named size to the next: about 5% each on an iPad, and never as
    /// little as a Mac ignores (`VirtualDisplayManager.reuseTolerance`).
    static let stepsPerSize = 5.0

    /// The slider's stop nearest to `position`.
    static func stop(nearest position: Double) -> Double { (position.clamped(-1, 1) * stepsPerSize).rounded() / stepsPerSize }

    /// The short side below which a device is a phone here: a Mac's virtual display refuses 2×
    /// under about 526 points and raises anything smaller to 560 (`VirtualDisplayGeometry`).
    static let phoneFloor: Double = 560

    /// A phone's short side in points for each size: Larger Text on the floor itself, Default with
    /// room for a portrait menu bar (1280 pixels at 2×, about a 3× phone's own width), More Space
    /// about a fifth more again.
    var phoneShortSide: Double {
        switch self {
        case .larger: Self.phoneFloor
        case .standard: 640
        case .moreSpace: 780
        }
    }

    /// `viewport` as the computer is asked to fit it: points times `factor`, scale divided by it,
    /// so the pixels stay the same. A phone (short side under `phoneFloor`) is scaled to
    /// `phoneShortSide` in its own shape instead, in even points, with the scale brought down to
    /// keep the pixels.
    /// On a Mac, Default asks for the device's own pixels (`pixelExact`) only when `panelNativeScale`
    /// is smaller than `viewport.scale` (iPadOS More Space).
    func applied(to viewport: Viewport, on host: HostPlatform?, panelNativeScale: Double? = nil) -> Viewport {
        let short = min(viewport.widthPoints, viewport.heightPoints)
        if short > 0, short < Self.phoneFloor {
            let ratio = phoneShortSide / short
            return Viewport(widthPoints: Self.even(viewport.widthPoints * ratio), heightPoints: Self.even(viewport.heightPoints * ratio),
                            scale: viewport.scale / ratio)
        }
        guard self != .standard else {
            if host == .macOS,
               let nativeScale = panelNativeScale,
               nativeScale > 0,
               viewport.scale > 0,
               nativeScale < viewport.scale {
                return Self.pixelExact(viewport, nativeScale: nativeScale)
            }
            return viewport
        }
        return Viewport(widthPoints: (viewport.widthPoints * factor).rounded(), heightPoints: (viewport.heightPoints * factor).rounded(),
                        scale: viewport.scale / factor)
    }

    /// `viewport` as the computer is asked to fit it at `position` on the slider: a named size as
    /// above, and between two of them as far between their points, even ones as a Mac's display has,
    /// with the scale brought along to keep the pixels.
    static func applied(at position: Double, to viewport: Viewport, on host: HostPlatform?, panelNativeScale: Double? = nil) -> Viewport {
        func named(_ size: DisplaySize) -> Viewport { size.applied(to: viewport, on: host, panelNativeScale: panelNativeScale) }
        guard viewport.widthPoints > 0, viewport.heightPoints > 0 else { return viewport }
        let position = position.clamped(-1, 1)
        if let size = DisplaySize(position: position) { return named(size) }
        // A small iPad window can put several stops below the Mac's 560-point floor.
        // Spread the intermediate stops over the space the virtual display can actually use.
        func endpoint(_ size: DisplaySize) -> Viewport {
            let view = named(size)
            guard host == .macOS else { return view }
            let floor = phoneFloor / min(view.widthPoints, view.heightPoints)
            let cap = 2560 / max(view.widthPoints, view.heightPoints)
            let factor = min(cap, max(1, floor))
            return Viewport(widthPoints: view.widthPoints * factor, heightPoints: view.heightPoints * factor,
                            scale: view.scale / factor)
        }
        let (fewer, more, part) = position < 0 ? (endpoint(.larger), endpoint(.standard), position + 1)
                                              : (endpoint(.standard), endpoint(.moreSpace), position)
        let width = even(fewer.widthPoints + (more.widthPoints - fewer.widthPoints) * part)
        return Viewport(widthPoints: width, heightPoints: even(fewer.heightPoints + (more.heightPoints - fewer.heightPoints) * part),
                        scale: fewer.scale * fewer.widthPoints / width)
    }

    /// The device's own pixels from a Mac for an iPadOS More Space panel (`nativeScale < viewport.scale`).
    /// The Mac's virtual display is always 2×, so points × 2 overstates a downsampled panel
    /// (for example 1600 × 1200 at 1.72× becomes 3200 × 2400 instead of 2752 × 2064). Rounded to
    /// even points at 2× to match `VirtualDisplayGeometry`.
    static func pixelExact(_ viewport: Viewport, nativeScale: Double) -> Viewport {
        Viewport(widthPoints: even(viewport.widthPoints * nativeScale / 2),
                 heightPoints: even(viewport.heightPoints * nativeScale / 2),
                 scale: 2)
    }

    private static func even(_ value: Double) -> Double { (value / 2).rounded() * 2 }
}

enum DeviceSort: String, CaseIterable, Identifiable {
    case name, lastConnected, connectionCount
    var id: String { rawValue }
    var label: String {
        switch self {
        case .name: "Name"
        case .lastConnected: "Last Connected"
        case .connectionCount: "Most Used"
        }
    }
    var symbol: String {
        switch self {
        case .name: "textformat"
        case .lastConnected: "clock"
        case .connectionCount: "chart.bar"
        }
    }
}

/// The identities of the saved computers, as `DeviceStore` last had them. A connection about to
/// learn a new computer's identity asks here whether another saved computer already has it.
/// Inside Tailscale nothing ties a sign-in to the connection it travels on, so a computer added
/// at one address could pass this device's handshake along to a computer it is already paired
/// with and be let in there as this device; the giveaway is that the "new" computer proves a key
/// already on record. The same computer saved twice meets the same refusal, and is told which
/// one to open.
@MainActor
final class SavedIdentities {
    static let shared = SavedIdentities()
    private var computers: [(id: UUID, name: String, key: Data)] = []

    func update(_ devices: [SavedDevice]) {
        computers = devices.compactMap { device in device.hostPublicKey.map { (device.id, device.name, $0) } }
    }

    /// The name of a saved computer other than `id` that has this identity.
    func owner(of key: Data, otherThan id: UUID?) -> String? {
        computers.first { $0.key == key && $0.id != id }?.name
    }

    /// What the person is told when `name`, never connected to before, proves `owner`'s identity.
    static func refusal(name: String, owner: String) -> String {
        "\(name) answered as \(owner), a computer you've already saved. If they're the same computer, open \(owner) instead. If not, don't connect to \(name)."
    }
}
