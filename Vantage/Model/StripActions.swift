import CoreGraphics
import Foundation
import VantageCore

// What the control strip, the session menu and the Mac menu bar need from a screen session to
// draw and flip its controls (`ScreenSessionModel` builds these).

/// The clipboard button has one destination (the computer) and two possible sources.
enum ClipboardCommand: String, CaseIterable {
    case pasteFromComputer, pasteFromDevice, sendClipboard

    func label(for host: HostNoun) -> String {
        switch self {
        case .pasteFromComputer:
            #if os(macOS)
            if !host.isWindows { return "Paste from Remote Mac" }
            #endif
            return "Paste from \(host.name)"
        case .pasteFromDevice: return "Paste from \(LocalDevice.thisCapitalized)"
        case .sendClipboard: return "Send Clipboard to \(host.name)"
        }
    }

    func symbol(for host: HostNoun) -> String {
        switch self {
        case .pasteFromComputer: host.symbol
        case .pasteFromDevice: LocalDevice.symbol
        case .sendClipboard: "doc.on.clipboard"
        }
    }
}

/// A press on the control strip's mic button.
enum DictationPress {
    case began
    /// `held` is true for a press of ~0.3 s or more (push-to-talk).
    case ended(held: Bool)
    /// The finger moved off as the start of a drag of the whole strip: undo what `began` did.
    case cancelled
    /// VoiceOver / Full Keyboard Access: start or stop in one action.
    case toggle
}

/// What the strip needs to draw and flip the Mac (or PC) Audio toggle.
struct MacAudioToggle {
    /// The user wants the host's sound here (and nothing has failed this session).
    var isOn = false
    /// Nil when the host can send audio; otherwise why the toggle is dimmed.
    var unavailableReason: String?
    var onToggle: () -> Void = {}
}

/// What the strip needs to draw and flip Curtain.
struct CurtainToggle {
    var isOn = false
    /// Nil when the host can do it; otherwise why the toggle is dimmed.
    var unavailableReason: String?
    var onToggle: () -> Void = {}
}

/// What the session menu needs to draw and flip Fit Display (PC) / Virtual Display (Mac).
struct FitDisplayToggle {
    var isOn = false
    /// Connected to a host that can fit its display to this device (matches the Mac Session menu).
    var isAvailable = false
    /// Why the toggle is dimmed while connected to a host that can't fit its display.
    var unavailableReason: String?
    var onToggle: () -> Void = {}
}

/// What the strip and session menu need for the Apps rail and Fill Windows (iPhone and iPad).
struct AppsAction {
    /// The running apps, for the strip's stack; nil when the host can't list them (a PC, an
    /// older Casement Host), which leaves the menu's Apps row out.
    var apps: RemoteApps?
    var isRailOpen = false
    var onToggleRail: () -> Void = {}
    /// The stack's frame on screen, for the rail's icons to fly out of.
    var onStackFrame: (CGRect) -> Void = { _ in }
    /// Fill Windows for this computer; `isFillAvailable` false leaves the row out.
    var fillsWindows = false
    var isFillAvailable = false
    var onToggleFill: () -> Void = {}
}

/// The strip's App Keys item, and your own shortcuts placed on the strip.
struct AppKeysAction {
    /// The running apps, for the front app's icon on the button; nil (a PC, an older host) shows
    /// the plain glyph.
    var apps: RemoteApps?
    var frontApp: RunningApp?
    var isOpen = false
    var onToggle: () -> Void = {}
    /// Sends one of your shortcuts from the strip.
    var onSend: (CustomShortcut) -> Void = { _ in }
}

/// The session menu's Quality choice.
struct QualityChoice {
    var selection: QualityPreset = .auto
    /// False in a Trackpad & Keyboard session, which has no picture.
    var isAvailable = true
    var onSelect: (QualityPreset) -> Void = { _ in }
}

extension QualityPreset {
    /// What Casement offers, in menu order (`maximum` is the host's alone).
    static let offered: [QualityPreset] = [.motion, .auto, .text]

    var label: String {
        switch self {
        case .motion: String(localized: "Fluid")
        case .auto: String(localized: "Balanced")
        case .text: String(localized: "Sharp Text")
        case .maximum: String(localized: "Maximum")
        }
    }

    /// What it trades, for the Edit sheet.
    var summary: String {
        switch self {
        case .motion: String(localized: "Fluid keeps motion smooth, at up to 120 frames per second, and never spends extra on a still screen.")
        case .auto: String(localized: "Balanced follows what's on the screen and sharpens text as soon as it stops moving.")
        case .text, .maximum: String(localized: "Sharp Text keeps text crisp, at some cost to motion on a slow connection.")
        }
    }
}

/// What the device's clipboard holds, as far as iOS says without reading it (no paste prompt):
/// the offer names it ("Send Link to Studio").
nonisolated enum ClipboardOfferKind: Equatable, Sendable {
    case text, link, picture

    var noun: String {
        switch self {
        case .text: String(localized: "Text")
        case .link: String(localized: "Link")
        case .picture: String(localized: "Picture")
        }
    }

    var symbol: String {
        switch self {
        case .text: "text.page"
        case .link: "link"
        case .picture: "photo"
        }
    }
}

/// What the strip needs for Send File and the Transfers list.
struct SendFileAction {
    /// Nil when the Mac can take files; otherwise why Send File is dimmed.
    var unavailableReason: String?
    /// Progress of the files moving now (0…1), or nil when nothing is.
    var progress: Double?
    /// Something has moved (or is moving) this session, so Transfers… is worth offering.
    var hasTransfers = false
    var onSend: () -> Void = {}
    var onSendPhotos: () -> Void = {}
    var onShowTransfers: () -> Void = {}
}
