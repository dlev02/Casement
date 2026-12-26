import Testing
@testable import VantageClientLogic

@Test func resizeBurstExtendsFromTheMostRecentChange() {
    var resize = ViewportResizeCoalescer()
    let start = ContinuousClock.now
    #expect(resize.delay(at: start) == .milliseconds(150))
    #expect(resize.delay(at: start + .seconds(1)) == .milliseconds(450))
    #expect(resize.delay(at: start + .seconds(2)) == .milliseconds(450))
    #expect(resize.delay(at: start + .seconds(4)) == .milliseconds(150))
}
