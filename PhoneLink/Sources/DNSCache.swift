import Foundation

/// Recent DNS responses, so repeated lookups don't each open a connection through the phone. A response is
/// kept for its TTL, up to 30 seconds.
public final class DNSCache: @unchecked Sendable {
  private static let maximumLifetime: TimeInterval = 30
  private static let limit = 512
  private let lock = NSLock()
  private var entries: [Data: (response: Data, storedAt: TimeInterval, expiry: TimeInterval)] = [:]

  public init() {}

  /// The response to an identical earlier query, carrying this query's ID and what's left of its TTLs.
  public func response(to query: Data, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Data? {
    guard let entry = lock.withLock({ entries[Self.key(query)] }), entry.expiry > now else { return nil }
    let age = UInt32(max(now - entry.storedAt, 0).rounded(.up))
    return query.prefix(2) + DNS.aged(entry.response, by: age).dropFirst(2)
  }

  public func store(_ response: Data, for query: Data, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
    guard let timeToLive = DNS.timeToLive(response), timeToLive > 0 else { return }
    lock.withLock {
      if entries.count >= Self.limit {
        entries = entries.filter { $0.value.expiry > now }
        if entries.count >= Self.limit { entries.removeAll() }
      }
      entries[Self.key(query)] = (response, now, now + min(timeToLive, Self.maximumLifetime))
    }
  }

  /// Everything but the ID. The flags and EDNS options stay in, since they change the response.
  private static func key(_ query: Data) -> Data {
    Data(query.dropFirst(2))
  }
}
