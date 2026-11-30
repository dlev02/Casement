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
        let restored = ledger.takeRestorations { now[$0] }
        #expect(restored.map(\.key) == ["a"])
        #expect(restored.first?.frame == CGRect(x: 100, y: 100, width: 800, height: 600))
        #expect(ledger.entries.isEmpty)
        #expect(ledger.shouldFill("a")) // on again later: a fresh start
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
        now["filled"] = portrait
        now["resized"] = portrait
        let restored = ledger.takeRestorations { now[$0] }
        #expect(restored.first { $0.key == "filled" }?.frame == CGRect(x: 100, y: 100, width: 800, height: 600))
        #expect(restored.first { $0.key == "resized" }?.frame == CGRect(x: 20, y: 40, width: 500, height: 400))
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
