import Foundation
@testable import PhoneLink
import Testing

@Suite struct UpstreamHealthTests {
  private final class Clock: @unchecked Sendable { var time: TimeInterval = 100 }

  private func make() -> (UpstreamHealth, Clock) {
    let clock = Clock()
    return (UpstreamHealth(now: { clock.time }), clock)
  }

  private func fail(_ health: UpstreamHealth, _ count: Int, hosts: Int, code: UInt8 = 1) {
    for index in 0..<count { health.failed(host: "h\(index % hosts)", replyCode: code) }
  }

  @Test func bypassesWhenMostConnectionsFailThenRetriesThePhone() {
    let (health, clock) = make()
    for _ in 0..<5 { health.connected() }
    fail(health, 10, hosts: 5)
    #expect(health.shouldBypass)
    clock.time += UpstreamHealth.bypassDuration
    #expect(!health.shouldBypass)
  }

  @Test func oneBrokenSiteDoesNotBypass() {
    let (health, _) = make()
    fail(health, 50, hosts: 3)
    #expect(!health.shouldBypass)
  }

  @Test func destinationErrorsDoNotBypass() {
    let (health, _) = make()
    for code: UInt8 in [4, 5, 6] { fail(health, 50, hosts: 20, code: code) }
    health.failed(host: "x", replyCode: nil)
    #expect(!health.shouldBypass)
  }

  @Test func mostlyWorkingPhoneDoesNotBypass() {
    let (health, _) = make()
    for _ in 0..<50 { health.connected() }
    fail(health, 20, hosts: 10)
    #expect(!health.shouldBypass)
  }

  @Test func oldFailuresExpire() {
    let (health, clock) = make()
    fail(health, 9, hosts: 9)
    clock.time += UpstreamHealth.window
    fail(health, 1, hosts: 1)
    #expect(!health.shouldBypass)
  }

  @Test func lateFailuresDoNotExtendTheBypass() {
    let (health, clock) = make()
    fail(health, 10, hosts: 5)
    clock.time += UpstreamHealth.bypassDuration - 1
    fail(health, 20, hosts: 5)
    clock.time += 1
    #expect(!health.shouldBypass)
  }
}
