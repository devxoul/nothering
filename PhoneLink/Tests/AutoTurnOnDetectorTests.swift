import PhoneLink
import Testing

@Suite struct AutoTurnOnDetectorTests {
  @Test func turnsOnAtTheFirstAnswerOnly() {
    var detector = AutoTurnOnDetector(turnOffDelay: 1)
    detector.setEnabled(true, now: 0)
    #expect(detector.refreshed(isReachable: false, startedAt: 0, now: 0) == nil)
    #expect(detector.refreshed(isReachable: true, startedAt: 10, now: 10) == .turnOn)
    #expect(detector.refreshed(isReachable: true, startedAt: 20, now: 20) == nil)
  }

  @Test func staysOnAfterOneMissedProbe() {
    var detector = reachableDetector()
    #expect(detector.refreshed(isReachable: false, startedAt: 10, now: 11) == .checkAgain)
    #expect(detector.refreshed(isReachable: true, startedAt: 12, now: 12) == nil)
    // The answer in between means this miss is a first one again.
    #expect(detector.refreshed(isReachable: false, startedAt: 20, now: 21) == .checkAgain)
  }

  @Test func turnsOffOnceAfterTwoMissedProbes() {
    var detector = reachableDetector()
    #expect(detector.refreshed(isReachable: false, startedAt: 10, now: 11) == .checkAgain)
    #expect(detector.refreshed(isReachable: false, startedAt: 12, now: 13) == .turnOff)
    #expect(detector.refreshed(isReachable: false, startedAt: 20, now: 21) == nil)
    #expect(detector.refreshed(isReachable: true, startedAt: 30, now: 30) == .turnOn)
  }

  @Test func ignoresMissesFromTheSameHiccup() {
    var detector = reachableDetector()
    #expect(detector.refreshed(isReachable: false, startedAt: 10, now: 11) == .checkAgain)
    // One that overlapped the first miss, then one that started right after it.
    #expect(detector.refreshed(isReachable: false, startedAt: 10.5, now: 11.5) == .checkAgain)
    #expect(detector.refreshed(isReachable: false, startedAt: 11, now: 12) == .checkAgain)
    #expect(detector.refreshed(isReachable: false, startedAt: 12, now: 13) == .turnOff)
  }

  @Test func staysOnWhenEnabledWhileTheProxyIsDown() {
    var detector = AutoTurnOnDetector(turnOffDelay: 1)
    #expect(detector.refreshed(isReachable: true, startedAt: 0, now: 0) == nil)
    #expect(detector.refreshed(isReachable: false, startedAt: 10, now: 11) == nil)
    detector.setEnabled(true, now: 15)
    #expect(detector.refreshed(isReachable: false, startedAt: 20, now: 21) == nil)
    #expect(detector.refreshed(isReachable: false, startedAt: 30, now: 31) == nil)
    #expect(detector.refreshed(isReachable: true, startedAt: 40, now: 40) == .turnOn)
  }

  @Test func staysOnWhenDisabledAndEnabledAgainAfterAMiss() {
    var detector = reachableDetector()
    #expect(detector.refreshed(isReachable: false, startedAt: 10, now: 11) == .checkAgain)
    detector.setEnabled(false, now: 11.2)
    detector.setEnabled(true, now: 11.5)
    #expect(detector.refreshed(isReachable: false, startedAt: 20, now: 21) == nil)
    #expect(detector.refreshed(isReachable: false, startedAt: 30, now: 31) == nil)
  }

  @Test func ignoresAMissThatBeganBeforeEnabling() {
    var detector = AutoTurnOnDetector(turnOffDelay: 1)
    _ = detector.refreshed(isReachable: true, startedAt: 0, now: 0)
    detector.setEnabled(true, now: 10.5)
    #expect(detector.refreshed(isReachable: false, startedAt: 10, now: 11) == nil)
    #expect(detector.refreshed(isReachable: false, startedAt: 20, now: 21) == .checkAgain)
    #expect(detector.refreshed(isReachable: false, startedAt: 22, now: 23) == .turnOff)
  }

  @Test func needsTwoMissesInTheNewMode() {
    var detector = reachableDetector()
    #expect(detector.refreshed(isReachable: false, startedAt: 10, now: 11) == .checkAgain)
    detector.modeChanged(now: 15)
    #expect(detector.refreshed(isReachable: false, startedAt: 15, now: 16) == .checkAgain)
    #expect(detector.refreshed(isReachable: false, startedAt: 17, now: 18) == .turnOff)
  }

  @Test func ignoresAMissThatBeganInTheOldMode() {
    var detector = reachableDetector()
    detector.modeChanged(now: 10.5)
    #expect(detector.refreshed(isReachable: false, startedAt: 10, now: 11) == nil)
    #expect(detector.refreshed(isReachable: false, startedAt: 12, now: 13) == .checkAgain)
  }

  @Test func ignoresAMissThatEndsAfterANewerAnswer() {
    var detector = reachableDetector()
    #expect(finish(&detector, isReachable: true, startedAt: 11, now: 11) == nil)
    #expect(finish(&detector, isReachable: false, startedAt: 10.5, now: 11.5) == nil)
    #expect(finish(&detector, isReachable: false, startedAt: 13, now: 14) == .checkAgain)
    #expect(finish(&detector, isReachable: false, startedAt: 15, now: 16) == .turnOff)
  }

  @Test func staysOnWhileTheProxyAnswersNowAndThen() {
    var detector = AutoTurnOnDetector()
    detector.setEnabled(true, now: 0)
    #expect(detector.refreshed(isReachable: true, startedAt: 0, now: 0) == .turnOn)
    for tick in 1...100 {
      let time = Double(tick * 4)
      // Answers once every 40 seconds.
      let action = detector.refreshed(isReachable: tick.isMultiple(of: 10), startedAt: time, now: time)
      #expect(action != .turnOff)
      #expect(action != .turnOn)
    }
  }

  @Test func turnsOffAfterAMinuteWithoutAnAnswer() {
    var detector = AutoTurnOnDetector()
    detector.setEnabled(true, now: 0)
    _ = detector.refreshed(isReachable: true, startedAt: 0, now: 0)
    #expect(detector.refreshed(isReachable: false, startedAt: 4, now: 4) == .checkAgain)
    #expect(detector.refreshed(isReachable: false, startedAt: 63, now: 63) == .checkAgain)
    #expect(detector.refreshed(isReachable: false, startedAt: 64, now: 64) == .turnOff)
  }

  @Test func acceptsRefreshesThatBeganTogether() {
    var detector = AutoTurnOnDetector(turnOffDelay: 1)
    let first = detector.accept(startedAt: 10)
    let second = detector.accept(startedAt: 10)
    #expect(first)
    #expect(second)
  }

  /// Ends a refresh the way the app does, which drops results that aren't accepted.
  private func finish(
    _ detector: inout AutoTurnOnDetector,
    isReachable: Bool,
    startedAt: Double,
    now: Double
  ) -> AutoTurnOnDetector.Action? {
    guard detector.accept(startedAt: startedAt) else { return nil }
    return detector.refreshed(isReachable: isReachable, startedAt: startedAt, now: now)
  }

  private func reachableDetector() -> AutoTurnOnDetector {
    var detector = AutoTurnOnDetector(turnOffDelay: 1)
    detector.setEnabled(true, now: 0)
    _ = detector.refreshed(isReachable: true, startedAt: 0, now: 0)
    return detector
  }
}
