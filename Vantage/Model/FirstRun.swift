import Foundation
import Observation

/// The first minutes with Casement: a short greeting, the welcome card, then the setup steps that
/// bring in the first computer and end inside its first session.
///
/// Shown once, on a launch with no computers saved. Someone who already has computers (an update,
/// or iCloud brought the list to a new device) never sees it, and a launch from a widget, Siri, a
/// link or a file skips the greeting. Setup reopens from Settings › Help › Set Up a Computer and
/// from the empty list. Where setup had got to is remembered (`SetupMemory`), and every step's
/// state is read again from the live world whenever the app comes back.
@MainActor
@Observable
final class FirstRun {
    static let shared = FirstRun()

    enum Phase: Equatable {
        /// The window swinging open; resolves into the welcome by itself or on a tap.
        case greeting
        /// The card: what Casement is, and one button.
        case welcome
        /// The steps, in the same full-screen flow.
        case setup
    }

    /// The first-launch flow on screen, nil when it isn't.
    var phase: Phase?
    /// Setup reopened later (Settings › Help, the empty list): a sheet of its own.
    var isShowingSetup = false

    /// The greeting and welcome have been seen (or were never needed).
    static let welcomedKey = "vantage.firstRun.welcomed"
    /// Setup was left open in the first-launch flow, so a relaunch goes straight back to it.
    static let inSetupKey = "vantage.firstRun.inSetup"

    private let defaults: UserDefaults
    #if DEBUG
    private static var forcedFirstLaunch = false
    #endif

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// At launch: decides whether the first-launch flow appears, and where it starts.
    /// `arrivingWithRequest` is a widget, Siri, link, file or debug connection: never delayed by
    /// the greeting.
    func begin(hasComputers: Bool, arrivingWithRequest: Bool) {
        #if DEBUG
        // Once per launch: the list appears again whenever a session closes.
        let forcing = !Self.forcedFirstLaunch
        Self.forcedFirstLaunch = true
        if forcing {
            switch ClientOptions.firstRunScreen {
            case "greeting": phase = .greeting; return
            case "welcome": phase = .welcome; return
            case "setup": phase = .setup; return
            default: break
            }
        }
        if ClientOptions.forcesFirstLaunch, forcing {
            defaults.removeObject(forKey: Self.welcomedKey)
            defaults.removeObject(forKey: Self.inSetupKey)
            defaults.removeObject(forKey: SetupMemory.defaultsKey)
            phase = .greeting
            return
        }
        if ClientOptions.openScreen != nil { return } // a debug screen for a screenshot
        #endif
        if hasComputers {
            // An update, or a list from iCloud: the welcome would only be in the way.
            defaults.set(true, forKey: Self.welcomedKey)
            defaults.removeObject(forKey: Self.inSetupKey)
            return
        }
        if defaults.bool(forKey: Self.inSetupKey) {
            phase = .setup
        } else if !defaults.bool(forKey: Self.welcomedKey) {
            phase = arrivingWithRequest ? .welcome : .greeting
        }
    }

    /// The greeting finished or was tapped away.
    func greetingEnded() {
        if phase == .greeting { phase = .welcome }
    }

    /// Continue on the welcome card.
    func startSetup() {
        defaults.set(true, forKey: Self.welcomedKey)
        defaults.set(true, forKey: Self.inSetupKey)
        phase = .setup
    }

    /// The flow is over: the first session is opening, or the person chose Later.
    func finish() {
        // Someone new starts at this release, rather than being told what changed in it. Set Up a
        // Computer reopened later (no phase) says nothing about that.
        if phase != nil { WhatsNewStore.recordFreshInstall(WhatsNewCatalog.current, in: defaults) }
        defaults.set(true, forKey: Self.welcomedKey)
        defaults.removeObject(forKey: Self.inSetupKey)
        phase = nil
        isShowingSetup = false
    }

    /// Computers arrived (iCloud, usually a second or two after launch) while the greeting or
    /// welcome was up: they're here already, so the welcome steps aside.
    func computersArrived() {
        guard phase == .greeting || phase == .welcome else { return }
        finish()
    }

    /// Settings › Help › Set Up a Computer, or the empty list.
    func showSetup() {
        if phase == nil { isShowingSetup = true }
    }
}

/// The steps, in the order a new person meets them.
nonisolated enum ComputerSetupStep: Int, CaseIterable, Identifiable, Sendable {
    /// Casement Host on the Mac or PC.
    case host
    /// Tailscale on this device.
    case tailscale
    /// The computer, added from the tailnet or by hand.
    case computer
    /// Pair once with the code Casement Host shows, and connect: the finish.
    case connect

    var id: Int { rawValue }
    var number: Int { rawValue + 1 }
}

/// What setup remembers across leaving the app (Safari, the App Store, the computer itself) and
/// relaunches. The rest of each step's state is read live.
nonisolated struct SetupMemory: Codable, Equatable, Sendable {
    /// The person moved past Get Casement Host (it's installed, or they'll do it at the computer).
    var hostAcknowledged = false
    /// The computer setup is working towards: the one added during setup.
    var computerID: UUID?

    static let defaultsKey = "vantage.setup.memory"

    static func load(from defaults: UserDefaults = .standard) -> SetupMemory {
        guard let data = defaults.data(forKey: defaultsKey),
              let memory = try? JSONDecoder().decode(SetupMemory.self, from: data) else { return SetupMemory() }
        return memory
    }

    /// The computer connected: the next Set Up a Computer starts afresh.
    static func forget(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: defaultsKey)
    }

    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}

/// Every step's state from what's true right now. Pure, so it is the same however the app got here.
struct SetupProgress: Equatable {
    var memory: SetupMemory
    /// Tailscale is connected on this device.
    var tailscaleActive: Bool
    /// The computer setup is working towards, if one is saved.
    var computerName: String?
    /// The last availability check of that computer (nil before the first answer).
    var availability: HostAvailability?

    /// Casement Host answered from the computer, so it's installed and running.
    var hostSeen: Bool {
        guard let availability else { return false }
        return ![.checking, .unavailable].contains(availability)
    }

    func isDone(_ step: ComputerSetupStep) -> Bool {
        switch step {
        case .host: hostSeen
        case .tailscale: tailscaleActive
        case .computer: computerName != nil
        case .connect: false // done inside the first session, where the flow ends
        }
    }

    /// The step to work on now: the first one not done, past Get Casement Host once the person
    /// has moved on from it (it turns into a check by itself when the computer answers).
    var current: ComputerSetupStep {
        ComputerSetupStep.allCases.first { step in
            !isDone(step) && !(step == .host && memory.hostAcknowledged)
        } ?? .connect
    }

    /// Steps finished, for the progress line.
    var doneCount: Int { ComputerSetupStep.allCases.filter(isDone).count }

    /// Ready to connect: Tailscale on and a computer saved (the host may still be catching up).
    var canConnect: Bool { tailscaleActive && computerName != nil }
}
