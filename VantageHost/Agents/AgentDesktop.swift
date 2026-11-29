import CoreGraphics
import Foundation
import VantageCore

// What an agent works on, behind protocols: the real Mac (`MacAgentDesktop`: ScreenCaptureKit,
// the accessibility tree, NSWorkspace, and the session's own input path), or the pretend desktop
// a synthetic host has (`SyntheticAgentDesktop`), so the whole feature runs and is tested
// headless and nothing acts on a real screen.

/// A display, in global points (CoreGraphics: origin at the main display's top left).
nonisolated struct AgentDisplay: Sendable, Equatable {
    var id: UInt32
    var name: String
    var frame: CGRect
    var isMain: Bool
}

nonisolated struct AgentWindow: Sendable, Equatable {
    var title: String
    var frame: CGRect
    var displayID: UInt32?
}

/// A running app with ordinary windows.
nonisolated struct AgentApp: Sendable, Equatable {
    var pid: Int32
    var bundleID: String?
    var name: String
    var isFront: Bool
    var isHidden: Bool
    var windows: [AgentWindow]
}

/// Things an element can do, as `read_ui` lists them.
nonisolated enum AgentElementAction: String, Sendable, CaseIterable {
    case press, showMenu, confirm, setValue, focus, scrollToVisible, increment, decrement, raise

    /// The word `read_ui` shows.
    var word: String {
        switch self {
        case .press: "press"
        case .showMenu: "menu"
        case .confirm: "confirm"
        case .setValue: "set"
        case .focus: "focus"
        case .scrollToVisible: "scroll"
        case .increment: "increment"
        case .decrement: "decrement"
        case .raise: "raise"
        }
    }
}

/// One element of an app's accessibility tree.
nonisolated struct AgentUINode: Sendable, Equatable {
    /// The desktop's handle for acting on it later.
    var ref: String
    var depth: Int
    /// "button", "text field", "secure text field" (from the AX role).
    var role: String
    /// The raw role ("AXButton"), for the policy.
    var axRole: String
    var label: String?
    var value: String?
    /// Global points.
    var frame: CGRect?
    var actions: [AgentElementAction]
    /// A password field: shown with no value and no actions.
    var isSecure: Bool
    var isFocused: Bool
    var isEnabled: Bool
}

nonisolated struct AgentUITree: Sendable, Equatable {
    var app: AgentApp
    var windowTitle: String?
    var nodes: [AgentUINode]
    /// More elements than `maxNodes`.
    var truncated: Bool
    /// Something to tell the agent ("Asked the app to expose its web content").
    var note: String?
}

/// Which window `read_ui` reads.
nonisolated enum AgentWindowChoice: Sendable, Equatable {
    case front
    case index(Int)
    case title(String)
}

nonisolated enum AgentOpenTarget: Sendable, Equatable {
    /// A name or bundle id.
    case app(String)
    case url(URL)
    case file(URL)
}

nonisolated enum AgentImageFormat: String, Sendable {
    case jpeg, png

    var mimeType: String { self == .png ? "image/png" : "image/jpeg" }
}

/// Lock, screen saver, secure input, and whatever else stops agents acting.
nonisolated struct AgentMacState: Sendable, Equatable {
    var isLocked = false
    var isScreenSaverRunning = false
    var isDisplayAsleep = false
    /// Secure Event Input: a password field has the keyboard.
    var isSecureInputOn = false
    /// A security or permission prompt, or Casement Host's own window, has the keyboard or is
    /// on top: its name.
    var blockingPrompt: String?
    /// Bundle id of the app in front.
    var frontBundleID: String?
}

nonisolated struct AgentClipboardText: Sendable, Equatable {
    var text: String?
    /// A password manager marked it concealed or transient.
    var isConcealed: Bool
}

/// Where an agent's pointer and keys go: the session's input path (`HostEnvironment.makeInputSink`
/// on a real host, so agents use whichever input path the devices use), or the pretend desktop.
nonisolated protocol AgentInput: AnyObject, Sendable {
    /// Display-local points, like a device's.
    func pointer(_ event: PointerEvent)
    func scroll(_ event: ScrollEvent)
    func key(_ event: KeyEvent)
    func type(_ text: String)
    func releaseAll()
}

nonisolated enum AgentDesktopError: Error, Equatable {
    /// For the agent, as is.
    case failed(String)
}

/// The desktop agents see and use.
nonisolated protocol AgentDesktop: Sendable {
    func displays() async -> [AgentDisplay]
    /// One still of `display` (or of `region` of it, in global points) at `pixelSize`, leaving
    /// Casement's own windows out.
    func screenshot(display: AgentDisplay, region: CGRect?, pixelSize: CGSize, format: AgentImageFormat) async throws -> Data
    /// Ordinary running apps, front first.
    func apps() async -> [AgentApp]
    /// The app whose window is at a global point, and that window's title.
    func app(at point: CGPoint) async -> (app: AgentApp?, windowTitle: String?)
    func readUI(pid: Int32, window: AgentWindowChoice, maxNodes: Int, maxDepth: Int) async throws -> AgentUITree
    /// Acts on an element from the latest `readUI`.
    func perform(_ action: AgentElementAction, on ref: String, value: String?) async throws
    /// The pointer, in global points.
    func pointerLocation() async -> CGPoint
    /// The app that would open a target, before opening it.
    func handler(for target: AgentOpenTarget) async -> (bundleID: String?, name: String)?
    /// Opens it; returns what happened, for the agent.
    func open(_ target: AgentOpenTarget, activate: Bool) async throws -> String
    /// Brings an app forward, as a Dock click does.
    func activate(pid: Int32) async throws
    func readClipboard() async -> AgentClipboardText
    func writeClipboard(_ text: String) async
    func macState() async -> AgentMacState
    /// Input aimed at a display (positions are display-local).
    func input(for display: AgentDisplay) -> any AgentInput
    /// The person's own keyboard, mouse and trackpad at the computer; nil stops listening.
    /// (Input from devices reaches the hub through their sessions.)
    func watchPerson(_ onInput: (@Sendable () -> Void)?) async
    /// While an agent holds the pointer: show it on the computer's screen (or stop).
    func showLease(agentName: String?, color: Int) async
}
