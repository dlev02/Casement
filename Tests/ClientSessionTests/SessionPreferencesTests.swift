import Testing
@testable import VantageClientLogic

@Test func temporaryCollapseRespectsManualExpansionAndAppMode() {
    var strip = ControlStripCollapseState(collapsed: false)
    strip.setAppMode(true)
    strip.collapseAutomatically()
    strip.setAppMode(false)
    #expect(!strip.isCollapsed)
    strip.collapseAutomatically()
    strip.setAppMode(true)
    strip.setAppMode(false)
    #expect(strip.isCollapsed)
    strip.setAppMode(true)
    strip.choose(false)
    strip.setAppMode(false)
    strip.collapseAutomatically()
    #expect(!strip.isCollapsed)
    strip.collapseForAction()
    #expect(strip.isCollapsed)
}

@Test func resizeBurstExtendsFromTheMostRecentChange() {
    var resize = ViewportResizeCoalescer()
    let start = ContinuousClock.now
    #expect(resize.delay(at: start) == .milliseconds(150))
    #expect(resize.delay(at: start + .seconds(1)) == .milliseconds(450))
    #expect(resize.delay(at: start + .seconds(2)) == .milliseconds(450))
    #expect(resize.delay(at: start + .seconds(4)) == .milliseconds(150))
}
