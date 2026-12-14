#if !os(visionOS)
import Foundation
import QuartzCore

/// Keeps a ProMotion screen refreshing at the stream's rate while frames are arriving, so a
/// 120 fps picture is shown at 120 Hz: a sample-buffer layer on its own doesn't ask the panel
/// for more than the system thinks its content needs. Once frames stop for half a second it
/// asks for little, so a still remote screen lets the panel slow down and save battery.
///
/// Tracks the applied high-refresh rate (not just active/idle) and watches power, thermal, and
/// display-change notifications so ProMotion recovers cleanly after Low Power Mode or temporary
/// thermal throttling clears — even when the session started while throttled.
///
/// The link holds this object until `stop`, which the view calls when it leaves its window.
final class StreamRefreshHint: NSObject {
    private let video: VideoStreamController
    private let screenMaximumFPS: () -> Int
    private var makeLink: ((Any, Selector) -> CADisplayLink?)?
    private var link: CADisplayLink?
    private var observers: [any NSObjectProtocol] = []
    /// The high-refresh target currently applied to `link.preferredFrameRateRange` (0 = slow/60 Hz).
    private var appliedHighFPS: Int = 0

    init(video: VideoStreamController, screenMaximumFPS: @escaping () -> Int = { DisplayFrameRate.screenMaximum() }) {
        self.video = video
        self.screenMaximumFPS = screenMaximumFPS
    }

    isolated deinit {
        stop()
    }

    /// Starts the hint with a link from `makeLink` (UIKit's `CADisplayLink(target:selector:)` /
    /// `UIScreen.displayLink(withTarget:selector:)`, AppKit's `NSView.displayLink(target:selector:)`);
    /// installs the link whenever the screen's hardware maximum exceeds 60 Hz (even if temporarily
    /// capped by Low Power Mode or thermal state) and re-evaluates on display/power changes.
    func start(makeLink: @escaping (Any, Selector) -> CADisplayLink?) {
        stop()
        self.makeLink = makeLink
        for name in DisplayFrameRate.changeNotifications {
            let observer = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.environmentChanged() }
            }
            observers.append(observer)
        }
        installLinkIfCapable()
    }

    func stop() {
        link?.invalidate()
        link = nil
        appliedHighFPS = 0
        makeLink = nil
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
    }

    private static let slow = CAFrameRateRange(minimum: 10, maximum: 60, preferred: 30)

    private func installLinkIfCapable() {
        guard link == nil, let makeLink, screenMaximumFPS() > 60,
              let created = makeLink(self, #selector(tick(_:))) else { return }
        created.preferredFrameRateRange = Self.slow
        appliedHighFPS = 0
        created.add(to: .main, forMode: .common)
        link = created
        applyPreferredRange(for: created, active: isStreamActive())
    }

    private func environmentChanged() {
        if screenMaximumFPS() <= 60 {
            link?.invalidate()
            link = nil
            appliedHighFPS = 0
            return
        }
        if link == nil {
            installLinkIfCapable()
            return
        }
        if let link {
            applyPreferredRange(for: link, active: isStreamActive())
        }
    }

    private func isStreamActive() -> Bool {
        let last = video.lastFrameUptimeNanos
        guard last != 0 else { return false }
        let idle = DispatchTime.now().uptimeNanoseconds &- last
        return idle < 500_000_000
    }

    private func applyPreferredRange(for link: CADisplayLink, active: Bool) {
        let currentFPS = DisplayFrameRate.current(screenMaximum: screenMaximumFPS())
        let desiredHighFPS = active && currentFPS > 60 ? currentFPS : 0
        guard desiredHighFPS != appliedHighFPS else { return }
        appliedHighFPS = desiredHighFPS
        link.preferredFrameRateRange = desiredHighFPS > 60
            ? CAFrameRateRange(minimum: 80, maximum: Float(desiredHighFPS), preferred: Float(desiredHighFPS))
            : Self.slow
    }

    @objc private func tick(_ link: CADisplayLink) {
        applyPreferredRange(for: link, active: isStreamActive())
    }
}
#endif
