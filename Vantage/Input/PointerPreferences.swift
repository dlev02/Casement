import Foundation

/// What a finger held still on the screen does (Settings → Controls → Touch and Hold).
nonisolated enum TouchAndHold: String, CaseIterable, Identifiable, Sendable {
    /// Picks up what's under the pointer: the button goes down on the hold, the finger drags,
    /// and lifting lets go. Held and lifted without moving, it's a click. The default, as before.
    case drag
    /// A secondary (right) click where the pointer is, the way a held finger opens a menu on iOS.
    case secondaryClick

    static let defaultsKey = "vantage.touchAndHold"

    var id: String { rawValue }
    var label: String { self == .drag ? "Drag" : "Secondary Click" }
}

/// The pointer settings every session reads (Settings → Controls), as one value so the session
/// model can tell when any of them changed.
nonisolated struct PointerPreferences: Equatable, Sendable {
    var touchAndHold = TouchAndHold.drag
    /// While a mouse or trackpad is connected, fingers touch the computer directly whatever the
    /// touch mode says: the pointer device already does the pointing.
    var directTouchWithPointer = true
    /// In Direct Touch, a one-finger swipe scrolls what's under the finger instead of dragging;
    /// Touch and Hold and Apple Pencil still drag.
    var directTouchOneFingerScroll = true
    /// Multiplies every scroll (`ScrollSpeed`).
    var scrollSpeed = ScrollSpeed.standard
    /// Mac Touchscreen: where fingers touch directly and the Mac takes real touches
    /// (`HostCapabilities.touch`), they reach it as touches rather than clicks and scrolls.
    var macTouch = true

    static let directTouchWithPointerKey = "vantage.directTouchWithPointer"
    static let directTouchOneFingerScrollKey = "vantage.directTouchOneFingerScroll"
    static let macTouchKey = "vantage.macTouch"

    static func read(from defaults: UserDefaults) -> PointerPreferences {
        PointerPreferences(
            touchAndHold: defaults.string(forKey: TouchAndHold.defaultsKey).flatMap(TouchAndHold.init(rawValue:)) ?? .drag,
            directTouchWithPointer: defaults.object(forKey: directTouchWithPointerKey) as? Bool ?? true,
            directTouchOneFingerScroll: defaults.object(forKey: directTouchOneFingerScrollKey) as? Bool ?? true,
            scrollSpeed: ScrollSpeed.clamped(defaults.object(forKey: ScrollSpeed.defaultsKey) as? Double ?? ScrollSpeed.standard),
            macTouch: defaults.object(forKey: macTouchKey) as? Bool ?? true)
    }
}

/// Settings → Controls → Trackpad → Scrolling Speed: how far the computer scrolls for each point
/// a finger, trackpad or wheel moves. Applied in `InputController.scroll`, the one scroll path every
/// client shares, so it reaches iPhone, iPad, Vision Pro and the Mac alike.
nonisolated enum ScrollSpeed {
    static let defaultsKey = "vantage.scrollSpeed"
    static let standard = 1.0
    static let range = 0.5...2.0

    static func clamped(_ speed: Double) -> Double { min(max(speed, range.lowerBound), range.upperBound) }

    /// The slider runs on a log scale, so the standard speed sits in the middle and half and
    /// double are the same distance from it.
    static func sliderValue(for speed: Double) -> Double { log2(clamped(speed)) }
    static func speed(forSliderValue value: Double) -> Double {
        // Snaps to 1× near the middle, where most people will want to come back to.
        abs(value) < 0.06 ? standard : clamped(pow(2, value))
    }
    static let sliderRange = log2(range.lowerBound)...log2(range.upperBound)

    /// `delta` at `speed`, in whole units: the host rounds every scroll to whole lines or pixels,
    /// so the fraction carries to the next event (at half speed every other notch scrolls a line)
    /// instead of being rounded away. A change of direction starts afresh. At the standard speed
    /// the delta passes through untouched.
    static func scaled(_ delta: Double, speed: Double, remainder: inout Double) -> Double {
        guard speed != standard else { return delta }
        guard delta != 0 else { return 0 }
        if remainder != 0, (remainder < 0) != (delta < 0) { remainder = 0 }
        remainder += delta * speed
        let whole = remainder.rounded(.towardZero)
        remainder -= whole
        return whole
    }
}
