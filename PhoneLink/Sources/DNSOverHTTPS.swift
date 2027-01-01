import Foundation
import Network
import Synchronization

/// DNS over HTTPS (RFC 8484) through the phone's SOCKS5 proxy. Lookups share one HTTP/2 connection per
/// resolver instead of opening one each.
public final class DNSOverHTTPS: Sendable {
  private static let timeout: TimeInterval = 3
  private let configuration: URLSessionConfiguration
  private let session: Mutex<URLSession>

  public convenience init(proxyPort: UInt16) {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.proxyConfigurations = [
      ProxyConfiguration(socksv5Proxy: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(integerLiteral: proxyPort))),
    ]
    self.init(configuration: configuration)
  }

  init(configuration: URLSessionConfiguration) {
    configuration.timeoutIntervalForRequest = Self.timeout
    configuration.timeoutIntervalForResource = Self.timeout
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    self.configuration = configuration
    session = Mutex(URLSession(configuration: configuration))
  }

  deinit {
    session.withLock { $0.finishTasksAndInvalidate() }
  }

  /// Sends one query to `resolver` and blocks until the response arrives. The URL should name the resolver
  /// by address, or looking it up would need DNS.
  public func exchange(_ query: Data, resolver: URL) throws -> Data {
    var request = URLRequest(url: resolver)
    request.httpMethod = "POST"
    request.setValue("application/dns-message", forHTTPHeaderField: "Content-Type")
    request.setValue("application/dns-message", forHTTPHeaderField: "Accept")
    request.httpBody = query

    let result = Mutex<Result<Data, LinkError>>(.failure(LinkError("DNS over HTTPS timed out", kind: .timedOut)))
    let finished = DispatchSemaphore(value: 0)
    // Starting a task on an invalidated session raises an exception, so `replace` has to wait.
    let (session, task) = session.withLock { session in
      let task = session.dataTask(with: request) { data, response, error in
        result.withLock { $0 = Self.answer(to: query, data, response, error) }
        finished.signal()
      }
      task.resume()
      return (session, task)
    }
    if finished.wait(timeout: .now() + Self.timeout) == .timedOut { task.cancel() }
    do {
      return try query.prefix(2) + result.withLock { try $0.get() }.dropFirst(2)
    } catch {
      replace(session)
      throw error
    }
  }

  private static func answer(
    to query: Data, _ data: Data?, _ response: URLResponse?, _ error: Error?
  ) -> Result<Data, LinkError> {
    if let error { return .failure(LinkError("DNS over HTTPS: \(error.localizedDescription)")) }
    let response = response as? HTTPURLResponse
    let status = response?.statusCode ?? 0
    guard status == 200, let data, DNS.isResponse(data, to: query) else {
      return .failure(LinkError("DNS over HTTPS: unexpected response (HTTP \(status))"))
    }
    // An HTTP cache on the way doesn't lower the TTLs itself (RFC 8484, section 5.1).
    let age = response?.value(forHTTPHeaderField: "Age").flatMap(UInt32.init) ?? 0
    return .success(DNS.aged(data, by: age))
  }

  /// Drops the connections of a session that failed, which may belong to a link that's gone. Lookups
  /// already running on it still finish.
  private func replace(_ failed: URLSession) {
    session.withLock { session in
      guard session === failed else { return }
      session = URLSession(configuration: configuration)
      failed.finishTasksAndInvalidate()
    }
  }
}
