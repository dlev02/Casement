import Foundation
import IOKit.pwr_mgt
import Observation
import os

/// Settings › General › Keep This Mac Awake (`power.keepAwake`, off by default): while it's on,
/// the Mac doesn't fall asleep on its own, so a device can reach it from anywhere. One
/// `PreventUserIdleSystemSleep` assertion for the app's lifetime, taken when the setting turns on
/// (or at launch with it on) and released when it turns off or the app quits; it shows in
/// `pmset -g assertions` as "Casement Host: Keep This Mac Awake". The display can still sleep,
/// and closing the lid still sleeps the Mac unless it's on power with an external display
/// (macOS's rule). Per-session display wakefulness is `PowerManager`'s, not this.
///
/// A synthetic host keeps the setting in its own defaults suite and never takes the assertion
/// unless DEBUG `--keep-awake` says so.
@MainActor
@Observable
final class KeepAwake {
    static let defaultsKey = "power.keepAwake"

    private let log = Logger(subsystem: "com.benjaminlevinson.vantage.host", category: "power")
    @ObservationIgnored private let defaults: UserDefaults
    /// Whether this copy may hold the assertion at all.
    @ObservationIgnored private let mayAssert: Bool
    @ObservationIgnored private var assertionID: IOPMAssertionID = 0

    var isOn: Bool {
        didSet {
            guard isOn != oldValue else { return }
            defaults.set(isOn, forKey: Self.defaultsKey)
            apply()
        }
    }

    /// Whether the assertion is held right now.
    var isHolding: Bool { assertionID != 0 }

    init(options: HostOptions = .shared) {
        let synthetic = options.syntheticCapture || options.allowsSelfCurtain
        defaults = synthetic ? UserDefaults(suiteName: "com.benjaminlevinson.vantage.synthetic")! : .standard
        mayAssert = !synthetic || options.keepAwakeForTesting
        isOn = defaults.bool(forKey: Self.defaultsKey) || options.keepAwakeForTesting
        apply()
    }

    private func apply() {
        if isOn, mayAssert { take() } else { release() }
    }

    private func take() {
        guard assertionID == 0 else { return }
        var id: IOPMAssertionID = 0
        let status = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                                 IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                 "Casement Host: Keep This Mac Awake" as CFString, &id)
        if status == kIOReturnSuccess {
            assertionID = id
            log.info("keep awake: holding the system-sleep assertion")
        } else {
            log.error("keep awake: couldn't create the assertion (\(status, privacy: .public))")
        }
    }

    /// Lets the Mac sleep again (setting off, or quitting).
    func release() {
        guard assertionID != 0 else { return }
        let status = IOPMAssertionRelease(assertionID)
        assertionID = 0
        log.info("keep awake: released the assertion (\(status, privacy: .public))")
    }
}
