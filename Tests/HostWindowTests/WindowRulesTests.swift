import CoreGraphics
import Testing
@testable import VantageHostWindows

/// Fill Windows must never touch a sheet, dialog or full-screen window, fill each window once,
/// and put back only windows still where it put them.
@Suite struct WindowRulesTests {
    static let standard = WindowTraits(role: "AXWindow", subrole: "AXStandardWindow")

    @Test func onlyOrdinaryMovableResizableWindowsFill() {
        #expect(WindowFillRule.isEligible(Self.standard))
        var traits = Self.standard
        for change: (inout WindowTraits) -> Void in [
            { $0.subrole = "AXDialog" }, { $0.subrole = "AXSystemDialog" }, { $0.subrole = "AXFloatingWindow" },
            { $0.role = "AXSheet" }, { $0.subrole = nil }, { $0.isFullScreen = true }, { $0.isMinimized = true },
            { $0.isModal = true }, { $0.canResize = false }, { $0.canMove = false },
        ] {
            traits = Self.standard
            change(&traits)
            #expect(!WindowFillRule.isEligible(traits), "\(traits)")
        }
    }

    @Test func visibleFrameBecomesAccessibilityCoordinates() {
        // A 1512 × 982 main display, menu bar 33 pt, Dock 70 pt at the bottom.
        let visible = CGRect(x: 0, y: 70, width: 1512, height: 879)
        #expect(WindowFillRule.accessibilityFrame(ofVisibleFrame: visible, mainDisplayHeight: 982) == CGRect(x: 0, y: 33, width: 1512, height: 879))
        // A second display above the main one has a negative y in Accessibility's coordinates.
        let above = CGRect(x: 0, y: 982, width: 2560, height: 1415)
        #expect(WindowFillRule.accessibilityFrame(ofVisibleFrame: above, mainDisplayHeight: 982).minY == -1415)
    }

    @Test func windowBelongsToTheScreenItOverlapsMost() {
        let screens = [CGRect(x: 0, y: 0, width: 1512, height: 982), CGRect(x: 1512, y: 0, width: 2560, height: 1440)]
        #expect(WindowFillRule.screen(for: CGRect(x: 1400, y: 100, width: 600, height: 400), among: screens) == 1)
        #expect(WindowFillRule.screen(for: CGRect(x: 100, y: 100, width: 600, height: 400), among: screens) == 0)
        #expect(WindowFillRule.screen(for: CGRect(x: 5000, y: 100, width: 10, height: 10), among: screens) == 1) // off every screen
        #expect(WindowFillRule.screen(for: .zero, among: []) == nil)
    }

    @Test func fillsOnceAndPutsBackOnlyUntouchedWindows() {
        var ledger = WindowFillLedger<String>()
        let screen = CGRect(x: 0, y: 33, width: 1512, height: 879)
        #expect(ledger.shouldFill("a"))
        ledger.recordFill("a", original: CGRect(x: 100, y: 100, width: 800, height: 600), filled: screen)
        ledger.recordFill("b", original: CGRect(x: 50, y: 60, width: 700, height: 500), filled: screen)
        ledger.recordFill("c", original: screen, filled: screen) // already filled: nothing to put back
        ledger.recordFill("gone", original: .zero, filled: screen)
        #expect(!ledger.shouldFill("a"))

        // "b" was resized by the person afterwards; a terminal stopped 1 pt short counts as in place.
        let now: [String: CGRect] = ["a": screen.insetBy(dx: 0.5, dy: 0.5), "b": CGRect(x: 10, y: 40, width: 900, height: 700), "c": screen]
        let ordered = ledger.keys(prioritizing: "b")
        #expect(ordered == ["b", "a", "c", "gone"])
        let restored = ordered.filter { key in
            guard let frame = now[key] else { return false }
            return ledger.restoration(for: key, current: frame) != nil
        }
        #expect(restored == ["a"])
        var placements = ManualPlacements<String>()
        placements.remember("b", screens: [screen])
        let sameGeometry = placements.contains("b", screens: [screen])
        let rotated = placements.contains("b", screens: [CGRect(x: 0, y: 33, width: 879, height: 1512)])
        #expect(sameGeometry && !rotated)
        #expect(ledger.restoration(for: "a", current: screen) == CGRect(x: 100, y: 100, width: 800, height: 600))
    }

    @Test func screensChangingFillWindowsAgainButLeaveThePersonsAlone() {
        let landscape = CGRect(x: 0, y: 33, width: 1210, height: 801)
        let other = CGRect(x: 1210, y: 0, width: 1512, height: 949)
        var ledger = WindowFillLedger<String>()
        ledger.recordFill("filled", original: CGRect(x: 100, y: 100, width: 800, height: 600), filled: landscape)
        ledger.recordFill("resized", original: CGRect(x: 20, y: 40, width: 500, height: 400), filled: landscape)
        ledger.recordFill("onOther", original: CGRect(x: 1300, y: 100, width: 600, height: 400), filled: other)
        ledger.recordFill("gone", original: .zero, filled: landscape)

        // Nothing changed shape: nothing to do, even for the window the person resized.
        var now: [String: CGRect] = ["filled": landscape, "resized": CGRect(x: 50, y: 60, width: 640, height: 480), "onOther": other]
        #expect(ledger.refits(currentFrame: { now[$0] }, screens: [landscape, other]).isEmpty)

        // The device turned to portrait: the virtual display's frame changed, and macOS squeezed
        // both its windows onto it. Both fill the new frame; the other screen's window stays.
        let portrait = CGRect(x: 0, y: 33, width: 560, height: 1185)
        now["filled"] = CGRect(x: 0, y: 33, width: 560, height: 801)
        now["resized"] = CGRect(x: 0, y: 60, width: 560, height: 480)
        let refits = ledger.refits(currentFrame: { now[$0] }, screens: [portrait, other])
        #expect(refits.map(\.key) == ["filled", "resized"])
        #expect(refits.allSatisfy { $0.target == portrait })
        for refit in refits { ledger.refilled(refit.key, filled: refit.target, target: refit.target) }

        // Still the frame from before the first fill to go back to.
        #expect(ledger.restoration(for: "filled", current: portrait) == CGRect(x: 100, y: 100, width: 800, height: 600))
        #expect(ledger.restoration(for: "resized", current: portrait) == CGRect(x: 20, y: 40, width: 500, height: 400))
    }

    @Test func virtualDisplayArrivingTakesOnlyUntouchedWindows() {
        let builtIn = CGRect(x: 0, y: 33, width: 1512, height: 879)
        let virtual = CGRect(x: -1210, y: 33, width: 1210, height: 801)
        var ledger = WindowFillLedger<String>()
        ledger.recordFill("untouched", original: CGRect(x: 10, y: 50, width: 700, height: 500), filled: builtIn)
        ledger.recordFill("moved", original: CGRect(x: 10, y: 50, width: 700, height: 500), filled: builtIn)
        let now = ["untouched": builtIn, "moved": CGRect(x: 200, y: 200, width: 600, height: 400)]
        let refits = ledger.refits(currentFrame: { now[$0] }, screens: [builtIn, virtual], preferring: 1)
        #expect(refits.map(\.key) == ["untouched"])
        #expect(refits.first?.target == virtual)
        #expect(WindowFillRule.screen(for: builtIn, among: [builtIn, virtual], preferring: 1) == 1)
        #expect(WindowFillRule.screen(for: builtIn, among: [builtIn, virtual], preferring: 5) == 0) // no such screen
    }

    @Test func ledgerStaysBounded() {
        var ledger = WindowFillLedger<Int>(limit: 3)
        for window in 0..<5 { ledger.recordFill(window, original: .zero, filled: .zero) }
        #expect(Set(ledger.entries.keys) == [2, 3, 4])
        ledger.forget(3)
        #expect(Set(ledger.entries.keys) == [2, 4])
    }

    @Test func textInputRoles() {
        for (role, subrole) in [("AXTextField", nil), ("AXTextArea", nil), ("AXComboBox", nil), ("AXTextField", "AXSecureTextField"),
                                ("AXTextField", "AXSearchField")] as [(String, String?)] {
            #expect(TextFocusRule.isTextInput(role: role, subrole: subrole, isValueSettable: true), "\(role) \(subrole ?? "")")
            // Read-only (a transcript, a log, a readonly textarea) or disabled: nothing to type into.
            #expect(!TextFocusRule.isTextInput(role: role, subrole: subrole, isValueSettable: false), "read-only \(role)")
            #expect(!TextFocusRule.isTextInput(role: role, subrole: subrole, isValueSettable: true, isEnabled: false), "disabled \(role)")
        }
        for role in ["AXButton", "AXWindow", "AXStaticText", "AXWebArea", "AXGroup"] {
            #expect(!TextFocusRule.isTextInput(role: role, subrole: nil, isValueSettable: true), "\(role)")
        }
        #expect(TextFocusRule.isTextInput(role: "AXGroup", subrole: nil, isEditable: true, isValueSettable: false))
        // A terminal's text area can't be set through Accessibility but takes typing; its other fields follow the rule.
        #expect(TextFocusRule.isTextInput(role: "AXTextArea", subrole: nil, isValueSettable: false, isTerminal: true))
        #expect(!TextFocusRule.isTextInput(role: "AXTextField", subrole: nil, isValueSettable: false, isTerminal: true))
    }

    /// A Copy or toolbar button that hands focus back to a chat's composer must not count as
    /// clicking the composer.
    @Test func focusAfterAClickCountsOnlyWhereTheClickLanded() {
        let composer = CGRect(x: 193, y: 600, width: 400, height: 60)
        #expect(TextFocusRule.match(click: CGPoint(x: 300, y: 630), fieldFrame: composer) == .inside)
        #expect(TextFocusRule.match(click: CGPoint(x: 190, y: 665), fieldFrame: composer) == .inside) // its padding
        #expect(TextFocusRule.match(click: CGPoint(x: 220, y: 420), fieldFrame: composer) == .outside) // Copy, above it
        #expect(TextFocusRule.match(click: CGPoint(x: 300, y: 680), fieldFrame: composer) == .outside)
        #expect(TextFocusRule.match(click: CGPoint(x: 300, y: 630), fieldFrame: nil) == .unknown)
        #expect(TextFocusRule.match(click: CGPoint(x: 300, y: 630), fieldFrame: CGRect(x: 300, y: 630, width: 0, height: 0)) == .unknown)
    }
}

extension WindowRulesTests {
    @Test func stageManagerReservesOnlyTheUncoveredStripOnWideDisplays() {
        var state = StageManagerState(isEnabled: true, autoHide: false, dockOnLeft: false)
        func target(_ width: CGFloat, inset: CGFloat = 0, ignore: Bool = false) -> CGRect {
            WindowFillRule.usableFrame(visibleFrame: CGRect(x: -1512 + inset, y: 30, width: width - inset, height: 800),
                                       screenFrame: CGRect(x: -1512, y: 0, width: width, height: 900),
                                       stageManager: state, ignoreStageManager: ignore)
        }
        #expect(target(1512, inset: 60) == CGRect(x: -1280, y: 30, width: 1280, height: 800))
        #expect(target(1210).width == 978)
        #expect(target(1092).width == 860)
        #expect(target(1091).width == 1091)
        #expect(target(1512, ignore: true).width == 1512)
        state.dockOnLeft = true
        state.measuredStripWidth = 400
        #expect(target(1512).maxX == -260)
        state.autoHide = true
        #expect(target(1512).maxX == 0)
        state.autoHide = false
        state.isEnabled = false
        #expect(target(1512).width == 1512)
    }

    @Test func stripMeasurementIgnoresOtherDisplaysAndOffEdgeWindows() {
        let display = CGRect(x: -1512, y: -100, width: 1512, height: 900)
        let tile = CGRect(x: -1500, y: 0, width: 200, height: 161)
        let noise = [tile.offsetBy(dx: 400, dy: 0), tile.offsetBy(dx: 0, dy: -500),
                     CGRect(x: -1512, y: 0, width: 270, height: 100), CGRect(x: -1512, y: 0, width: 240, height: 30)]
        #expect(StageManagerLayout.measureStripWidth(from: noise, in: display, stripOnRight: false) == nil)
        #expect(StageManagerLayout.measureStripWidth(from: noise + [tile], in: display, stripOnRight: false) == 226)
        let right = CGRect(x: -110, y: 200, width: 100, height: 120)
        #expect(StageManagerLayout.measureStripWidth(from: [tile, right], in: display, stripOnRight: true) == 140)
        #expect(StageManagerLayout.measureStripWidth(from: [right, right.offsetBy(dx: -160, dy: 0)], in: display, stripOnRight: true) == 260)
    }

    @Test func stripReservesGrowIndependentlyUntilTheConfigurationChanges() {
        var state = StageManagerState(isEnabled: true, autoHide: false, dockOnLeft: false)
        let frame = CGRect(x: 0, y: 0, width: 1512, height: 900)
        let displays: [CGDirectDisplayID: CGRect] = [1: frame, 2: frame.offsetBy(dx: 1512, dy: 0)]
        var cache = StageManagerReserves()
        cache.configure(state, displays: displays)
        cache.grow(1, measured: 251)
        cache.grow(2, measured: 180)
        cache.configure(state, displays: displays)
        cache.grow(1, measured: 240)
        #expect(cache.widths == [1: 251, 2: 232])
        state.dockOnLeft = true
        cache.configure(state, displays: displays)
        #expect(cache.widths.isEmpty)
        cache.grow(1, measured: 255)
        cache.configure(state, displays: [1: frame])
        #expect(cache.widths.isEmpty)
    }

    @Test func duplicateFilledWindowsPreferFocusThenMainAndKeepAmbiguousGeometry() {
        let bounds = CGRect(x: 0, y: 32, width: 1512, height: 800)
        func match(_ focus: Int?, _ main: Int?) -> WindowMatch<Int> {
            WindowMatch.resolve([1, 2], bounds: bounds, frame: { $0 == 3 ? .zero : bounds },
                                focused: { focus }, main: { main })
        }
        guard case .matched(2) = match(2, 1), case .matched(1) = match(3, 1),
              case .ambiguous = match(nil, 3) else {
            Issue.record("Overlapping windows lost their focus priority or appeared missing")
            return
        }
    }

    @Test func changingOnlyTheStripLeavesManualMovesAlone() {
        let physical = CGRect(x: 0, y: 0, width: 1512, height: 900)
        let visible = CGRect(x: 0, y: 32, width: 1512, height: 800)
        let usable = CGRect(x: 232, y: 32, width: 1280, height: 800)
        var ledger = WindowFillLedger<Int>()
        for key in 0...1 { ledger.recordFill(key, original: .zero, filled: visible, displayFrame: physical) }
        let refits = ledger.refits(currentFrame: { $0 == 0 ? visible : visible.insetBy(dx: 20, dy: 50) },
                                   screens: [usable], displayFrames: [physical])
        #expect(refits.map(\.key) == [0])
        ledger.refilled(0, filled: usable, target: usable, displayFrame: physical)
        #expect(ledger.refits(currentFrame: { _ in usable.offsetBy(dx: 20, dy: 0) },
                              screens: [visible], displayFrames: [physical]).isEmpty)
    }

    @Test func restoreOnlyAJumpIntoTheStrip() {
        let usable = CGRect(x: 232, y: 30, width: 1000, height: 800)
        let previous = usable.insetBy(dx: 20, dy: 30)
        func restore(_ current: CGRect, right: Bool = false, old: CGRect? = nil) -> CGPoint? {
            WindowFillRule.stageManagerRestoreOrigin(previous: old ?? previous, current: current, usableFrame: usable, stripOnRight: right)
        }
        let shifted = previous.offsetBy(dx: -60, dy: 0)
        #expect(restore(shifted) == previous.origin)
        #expect(restore(previous.offsetBy(dx: 60, dy: 0), right: true) == previous.origin)
        #expect(restore(previous.offsetBy(dx: -10, dy: 0)) == nil)
        #expect(restore(shifted, right: true) == nil)
        #expect(restore(shifted.insetBy(dx: 3, dy: 0)) == nil)
        #expect(restore(shifted, old: shifted) == nil)
        #expect(restore(shifted, old: previous.offsetBy(dx: 200, dy: 0)) == nil)
    }

    @Test func restoreUsesTheManualFrameAndOriginalStripWithTwoPointRounding() {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 900)
        let usable = CGRect(x: 232, y: 30, width: 1280, height: 800)
        let manual = CGRect(x: 230, y: 70, width: 900, height: 650)
        let saved = MinimizedWindow(frame: manual, usable: usable, displayID: 1, screen: screen, stripOnRight: false)
        let grown = CGRect(x: 244, y: 30, width: 1268, height: 800)
        var jumped = manual.offsetBy(dx: -60, dy: 1)
        jumped.size.width += 2
        #expect(saved.restoreOrigin(current: jumped, displayID: 1, screen: screen, usable: grown) == manual.origin)
        #expect(saved.restoreOrigin(current: jumped, displayID: 2, screen: screen, usable: grown) == nil)
        jumped.size.width += 1
        #expect(saved.restoreOrigin(current: jumped, displayID: 1, screen: screen, usable: grown) == nil)
        #expect(saved.restoreOrigin(current: manual.offsetBy(dx: 100, dy: 0), displayID: 1, screen: screen, usable: grown) == nil)
    }

    @Test func promptWatchRejectsImpostorsAndBannersAndClipsToTheDisplay() {
        let display = CGRect(x: -1000, y: 100, width: 1000, height: 800)
        let frame = CGRect(x: -1100, y: 300, width: 400, height: 200)
        func decision(_ owner: String, path: String = "/System/Library/", verified: Bool = false,
                      rect: CGRect? = nil, secure: Bool = false, inputPID: Int32? = nil, inputPath: String = "") -> Bool? {
            PromptRule.acceptsPassword(owner: owner, executable: path + owner, pid: 42, verifiedLittleSnitch: verified,
                                       frame: rect ?? frame, layer: 0, display: display,
                                       secureInput: .init(active: secure, pid: inputPID, executable: inputPath))
        }
        #expect(decision("SecurityAgent", path: "/Applications/") == nil)
        for owner in ["SecurityAgent", "coreautha", "LocalAuthenticationRemoteService", "CoreServicesUIAgent"] {
            #expect(decision(owner, inputPID: 42) == false)
            #expect(decision(owner, secure: true, inputPID: 42) == true)
            #expect(decision(owner, secure: true, inputPID: 99, inputPath: "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal") == false)
            #expect(decision(owner, secure: true, inputPID: 99, inputPath: "/usr/libexec/coreautha") == true)
            #expect(decision(owner, secure: true, inputPID: 99, inputPath: "/Applications/coreautha") == false)
        }
        #expect(decision("CoreServicesUIAgent", secure: true) == true)
        #expect(!PromptRule.SecureInput(active: true, pid: nil, executable: "").allows(42, requireOwner: true))
        #expect(!PromptRule.SecureInput(active: true, pid: 99, executable: "/usr/bin/Terminal").allows(42, requireOwner: true))
        #expect(PromptRule.SecureInput(active: true, pid: 42, executable: "").allows(42, requireOwner: true))
        #expect(decision("Agent", secure: true) == nil)
        #expect(decision("Agent", verified: true, secure: true) == false)
        #expect(decision("Agent", verified: true, rect: CGRect(x: -320, y: 120, width: 310, height: 180)) == nil)
        #expect(decision("UserNotificationCenter", rect: CGRect(x: -320, y: 120, width: 310, height: 110)) == nil)
        #expect(decision("UserNotificationCenter") == false)
        #expect(PromptRule.normalized(frame, in: display) == CGRect(x: 0, y: 0.25, width: 0.3, height: 0.25))
        #expect(PromptRule.normalized(.zero, in: display) == nil)
    }
}
