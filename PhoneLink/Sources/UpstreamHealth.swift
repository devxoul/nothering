import Foundation

/// Notices when the phone's proxy still answers greetings but can't open connections, so new flows
/// can bypass it for a while instead of each waiting out the phone's 15-second connect deadline.
public final class UpstreamHealth: @unchecked Sendable {
  static let window: TimeInterval = 15
  static let bypassDuration: TimeInterval = 30
  static let minimumFailures = 10
  static let minimumHosts = 4
  static let failureRatio = 0.6

  private let lock = NSLock()
  private let now: @Sendable () -> TimeInterval
  private var outcomes: [(time: TimeInterval, failedHost: String?)] = []
  private var bypassUntil: TimeInterval = 0

  public init(now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
    self.now = now
  }

  public var shouldBypass: Bool {
    lock.withLock { now() < bypassUntil }
  }

  public func connected() {
    lock.withLock { append(failedHost: nil) }
  }

  /// Returns true when this failure starts a bypass. Only "general failure" (1) and "network
  /// unreachable" (3) speak for the phone; refusals, DNS misses and timeouts are often the destination's.
  @discardableResult
  public func failed(host: String, replyCode: UInt8?) -> Bool {
    guard let replyCode, [0x01, 0x03].contains(replyCode) else { return false }
    return lock.withLock {
      let time = now()
      // Connections started before the bypass keep failing during it, and mustn't extend it.
      guard time >= bypassUntil else { return false }
      append(failedHost: host)
      let failures = outcomes.compactMap(\.failedHost)
      guard failures.count >= Self.minimumFailures, Set(failures).count >= Self.minimumHosts,
            Double(failures.count) >= Self.failureRatio * Double(outcomes.count)
      else { return false }
      bypassUntil = time + Self.bypassDuration
      outcomes.removeAll()
      return true
    }
  }

  private func append(failedHost: String?) {
    let time = now()
    outcomes.removeAll { $0.time <= time - Self.window }
    outcomes.append((time, failedHost))
  }
}
