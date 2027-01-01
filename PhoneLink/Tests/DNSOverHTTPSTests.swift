import Foundation
@testable import PhoneLink
import Testing

private let query = Data([0x12, 0x34, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 1, 97, 0, 0, 1, 0, 1])

/// A response to `query` with one A record.
private func response(id: [UInt8] = [0x12, 0x34], name: UInt8 = 97, timeToLive: UInt8 = 20) -> Data {
  Data(id + [0x81, 0x80, 0, 1, 0, 1, 0, 0, 0, 0, 1, name, 0, 0, 1, 0, 1]
    + [0xC0, 12, 0, 1, 0, 1, 0, 0, 0, timeToLive, 0, 4, 192, 0, 2, 1])
}

/// Answers a DNS over HTTPS request according to its path.
private final class StubResolver: URLProtocol {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}

  override func startLoading() {
    let isValid = request.httpMethod == "POST"
      && request.value(forHTTPHeaderField: "Content-Type") == "application/dns-message"
      && body() == query
    let path = request.url?.lastPathComponent
    let answer = response(id: [0, 0])
    let data = switch path {
    case "echo": query
    case "mismatch": response(name: 98)
    case "cut": answer.dropLast()
    default: answer
    }
    let response = HTTPURLResponse(
      url: request.url!, statusCode: isValid && path != "error" ? 200 : 503, httpVersion: nil,
      headerFields: path == "aged" ? ["Age": "18"] : nil
    )!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }

  /// URLSession hands a protocol the body as a stream.
  private func body() -> Data {
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var buffer = [UInt8](repeating: 0, count: 512)
    let count = stream.read(&buffer, maxLength: buffer.count)
    return Data(buffer.prefix(max(count, 0)))
  }
}

@Suite struct DNSOverHTTPSTests {
  private let client: DNSOverHTTPS

  init() {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubResolver.self]
    client = DNSOverHTTPS(configuration: configuration)
  }

  private func exchange(_ path: String) throws -> Data {
    try client.exchange(query, resolver: #require(URL(string: "https://192.0.2.1/\(path)")))
  }

  @Test func postsTheQueryAndRestoresItsID() throws {
    #expect(try exchange("ok") == response())
  }

  @Test(arguments: ["error", "echo", "mismatch", "cut"])
  func rejectsAnythingButAResponseToTheQuery(path: String) throws {
    #expect(throws: LinkError.self) { try exchange(path) }
    #expect(try exchange("ok") == response())
  }

  @Test func subtractsTheTimeSpentInAnHTTPCache() throws {
    #expect(try exchange("aged") == response(timeToLive: 2))
  }

  @Test func aFailureDoesNotDisturbOtherLookups() {
    DispatchQueue.concurrentPerform(iterations: 400) { number in
      if number.isMultiple(of: 2) {
        #expect(throws: LinkError.self) { try exchange("error") }
      } else {
        #expect(throws: Never.self) { try exchange("ok") }
      }
    }
  }
}
