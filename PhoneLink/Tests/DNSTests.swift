import Darwin
import Foundation
import PhoneLink
import Testing

private func query(_ name: String) -> Data {
  var message: [UInt8] = [0x12, 0x34, 0x01, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0]
  for label in name.split(separator: ".") {
    message.append(UInt8(label.utf8.count))
    message += Array(label.utf8)
  }
  return Data(message + [0, 0x00, 0x01, 0x00, 0x01])
}

@Suite struct DNSTests {
  @Test func readsQueryName() {
    #expect(DNS.queryName(query("WWW.Example.com")) == "www.example.com")
    #expect(DNS.queryName(Data([0x12, 0x34])) == nil)
  }

  @Test func readsAnswerAddresses() {
    var response = [UInt8](query("example.com"))
    response[2] = 0x81
    response[3] = 0x80
    response[7] = 3
    let cname: [UInt8] = [3] + Array("cdn".utf8) + [3] + Array("net".utf8) + [0]
    response += [0xC0, 0x0C, 0x00, 0x05, 0x00, 0x01, 0, 0, 0, 60, 0, UInt8(cname.count)] + cname
    response += [0xC0, 0x29, 0x00, 0x01, 0x00, 0x01, 0, 0, 0, 60, 0, 4, 93, 184, 216, 34]
    let ipv6: [UInt8] = [0x26, 0x06, 0x28, 0x00] + [UInt8](repeating: 0, count: 11) + [1]
    response += [0xC0, 0x29, 0x00, 0x1C, 0x00, 0x01, 0, 0, 0, 60, 0, 16] + ipv6

    #expect(DNS.answerAddresses(Data(response)) == [Data([93, 184, 216, 34]), Data(ipv6)])
    #expect(DNS.answerAddresses(Data(response.dropLast(8))) == [Data([93, 184, 216, 34])])
    #expect(DNS.answerAddresses(Data([0x12, 0x34])) == [])
  }

  @Test func answersServerFailureToTheQuery() throws {
    var request = [UInt8](query("example.com"))
    request[11] = 1
    let question = request[12...]
    let opt: [UInt8] = [0, 0x00, 0x29, 0x10, 0x00, 0, 0, 0, 0, 0, 0]

    let response = [UInt8](try #require(DNS.serverFailure(for: Data(request + opt))))
    #expect(response[0...1] == [0x12, 0x34])
    #expect(response[2...3] == [0x81, 0x82])
    #expect(response[4...11] == [0, 1, 0, 0, 0, 0, 0, 0])
    #expect(response[12...] == question)
    #expect(DNS.serverFailure(for: Data([0x12, 0x34])) == nil)
    #expect(DNS.serverFailure(for: query("example.com").dropLast(2)) == nil)
  }

  @Test(arguments: [
    ("my-mac", true),
    ("my-mac.tail1234.ts.net", true),
    ("github.com", false),
    ("tsnet.example.com", false),
  ])
  func classifiesTailscaleNames(name: String, isTailscale: Bool) {
    #expect(DNS.isTailscaleName(name) == isTailscale)
  }

  @Test(arguments: [
    (Data([127, 0, 2, 2]), false),
    (Data([UInt8](repeating: 0, count: 15) + [1]), false),
    (Data([162, 159, 36, 1]), false),
    (Data([1, 1, 1, 1]), true),
  ])
  func resolvesThroughPhoneOnlyForPublicResolvers(server: Data, viaPhone: Bool) {
    let tunneled = Data([162, 159, 36, 1])
    #expect(DNS.resolvesThroughPhone("github.com", server: server, phoneReachable: true) { $0 == tunneled } == viaPhone)
  }

  @Test func resolvesDirectlyWhenThePhoneIsUnreachable() {
    #expect(!DNS.resolvesThroughPhone("github.com", server: Data([1, 1, 1, 1]), phoneReachable: false) { _ in false })
  }

  @Test func exchangesOverTCPFraming() throws {
    var fds: [Int32] = [0, 0]
    #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    defer { fds.forEach { close($0) } }
    let request = query("example.com")
    let response = Data([0xAB, 0xCD, 0xEF])

    Thread.detachNewThread {
      var header = [UInt8](repeating: 0, count: 2)
      _ = read(fds[1], &header, 2)
      var body = [UInt8](repeating: 0, count: Int(header[0]) << 8 | Int(header[1]))
      _ = read(fds[1], &body, body.count)
      if Data(body) == request {
        let reply: [UInt8] = [0x00, 0x03, 0xAB, 0xCD, 0xEF]
        _ = write(fds[1], reply, reply.count)
      }
    }
    #expect(try DNS.exchangeOverTCP(fds[0], query: request) == response)
  }
}
