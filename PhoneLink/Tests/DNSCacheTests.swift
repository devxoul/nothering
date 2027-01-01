import Foundation
import PhoneLink
import Testing

@Suite struct DNSCacheTests {
  private let question: [UInt8] = [1, 97, 0, 0, 1, 0, 1]

  private func query(id: UInt8, flags: UInt8 = 0x01) -> Data {
    Data([0, id, flags, 0, 0, 1, 0, 0, 0, 0, 0, 0] + question)
  }

  /// A response to `query(id: 1)` with one A record per TTL.
  private func response(timesToLive: [UInt8], flags: [UInt8] = [0x81, 0x80]) -> Data {
    let records = timesToLive.flatMap { [0xC0, 12, 0, 1, 0, 1, 0, 0, 0, $0, 0, 4, 192, 0, 2, 1] as [UInt8] }
    return Data([0, 1] + flags + [0, 1, 0, UInt8(timesToLive.count), 0, 0, 0, 0] + question + records)
  }

  @Test func answersTheSameQuestionWithTheNewQueryID() {
    let cache = DNSCache()
    let stored = response(timesToLive: [60])
    cache.store(stored, for: query(id: 1), now: 0)
    #expect(cache.response(to: query(id: 2), now: 0) == Data([0, 2]) + stored.dropFirst(2))
    // Other flags, such as checking disabled, ask for a different response.
    #expect(cache.response(to: query(id: 2, flags: 0), now: 1) == nil)
  }

  @Test func keepsAResponseForItsShortestTTL() {
    let cache = DNSCache()
    cache.store(response(timesToLive: [20, 5]), for: query(id: 1), now: 0)
    #expect(cache.response(to: query(id: 1), now: 4.9) != nil)
    #expect(cache.response(to: query(id: 1), now: 5) == nil)
  }

  @Test func returnsWhatIsLeftOfTheTTLs() {
    let cache = DNSCache()
    cache.store(response(timesToLive: [20, 5]), for: query(id: 1), now: 0)
    #expect(cache.response(to: query(id: 1), now: 4) == response(timesToLive: [16, 1]))
  }

  @Test func capsLongTTLs() {
    let cache = DNSCache()
    cache.store(response(timesToLive: [200]), for: query(id: 1), now: 0)
    #expect(cache.response(to: query(id: 1), now: 29.9) != nil)
    #expect(cache.response(to: query(id: 1), now: 30) == nil)
  }

  @Test func skipsResponsesThatMustNotBeReused() {
    let cache = DNSCache()
    let unusable = [
      response(timesToLive: [0]),
      response(timesToLive: []),
      response(timesToLive: [60], flags: [0x81, 0x82]), // SERVFAIL
      response(timesToLive: [60], flags: [0x83, 0x80]), // truncated
    ]
    for response in unusable {
      cache.store(response, for: query(id: 1), now: 0)
      #expect(cache.response(to: query(id: 1), now: 0) == nil)
    }
  }
}
