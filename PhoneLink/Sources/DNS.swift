import Darwin
import Foundation

public enum DNS {
  /// The first question's name in a DNS message, lowercased, without the trailing dot.
  public static func queryName(_ message: Data) -> String? {
    let bytes = [UInt8](message)
    guard bytes.count > 12, Int(bytes[4]) << 8 | Int(bytes[5]) >= 1 else { return nil }
    var labels: [String] = []
    var index = 12
    while index < bytes.count {
      let length = Int(bytes[index])
      if length == 0 { return labels.joined(separator: ".").lowercased() }
      guard length < 64, index + 1 + length <= bytes.count else { return nil }
      labels.append(String(decoding: bytes[(index + 1)...(index + length)], as: UTF8.self))
      index += 1 + length
    }
    return nil
  }

  private struct Record {
    let isAnswer: Bool
    let type: Int
    let timeToLive: UInt32
    /// Where the TTL is in the message.
    let timeToLiveIndex: Int
    let data: Data
  }

  /// The IPv4 and IPv6 addresses (A and AAAA records) in a DNS response's answer section.
  public static func answerAddresses(_ message: Data) -> [Data] {
    records([UInt8](message)).records
      .filter { $0.isAnswer && (($0.type == 1 && $0.data.count == 4) || ($0.type == 28 && $0.data.count == 16)) }
      .map(\.data)
  }

  /// How long a complete, successful response may be reused: the shortest TTL in its answer section.
  /// Nil for errors, truncated responses and responses without answers.
  static func timeToLive(_ message: Data) -> TimeInterval? {
    let bytes = [UInt8](message)
    guard bytes.count >= 12, bytes[2] & 0x02 == 0, bytes[3] & 0x0F == 0 else { return nil }
    return records(bytes).records.filter(\.isAnswer).map { TimeInterval($0.timeToLive) }.min()
  }

  /// A response with its TTLs lowered by the `seconds` it spent in a cache.
  static func aged(_ message: Data, by seconds: UInt32) -> Data {
    var bytes = [UInt8](message)
    // The TTL field of an OPT record (41) holds flags instead.
    for record in records(bytes).records where record.type != 41 {
      let timeToLive = record.timeToLive - min(seconds, record.timeToLive)
      for offset in 0..<4 {
        bytes[record.timeToLiveIndex + offset] = UInt8(truncatingIfNeeded: timeToLive >> (24 - 8 * offset))
      }
    }
    return Data(bytes)
  }

  /// Whether `message` is a well-formed response to `query`'s question. IDs aren't compared.
  static func isResponse(_ message: Data, to query: Data) -> Bool {
    let bytes = [UInt8](message), queryBytes = [UInt8](query)
    guard bytes.count >= 12, queryBytes.count >= 12, bytes[2] & 0x80 != 0, records(bytes).isComplete,
          bytes[4..<6] == queryBytes[4..<6], let name = queryName(message), name == queryName(query),
          let end = skipName(bytes, from: 12), let queryEnd = skipName(queryBytes, from: 12),
          end + 4 <= bytes.count, queryEnd + 4 <= queryBytes.count
    else { return false }
    return bytes[end..<end + 4].elementsEqual(queryBytes[queryEnd..<queryEnd + 4]) // type and class
  }

  /// The records of a message's answer, authority and additional sections, up to where it's cut or malformed.
  private static func records(_ bytes: [UInt8]) -> (records: [Record], isComplete: Bool) {
    guard bytes.count >= 12 else { return ([], false) }
    let counts = stride(from: 4, to: 12, by: 2).map { Int(bytes[$0]) << 8 | Int(bytes[$0 + 1]) }
    var index = 12
    for _ in 0..<counts[0] {
      guard let end = skipName(bytes, from: index), end + 4 <= bytes.count else { return ([], false) }
      index = end + 4
    }
    var records: [Record] = []
    for number in 0..<counts[1...].reduce(0, +) {
      guard let end = skipName(bytes, from: index), end + 10 <= bytes.count else { return (records, false) }
      let start = end + 10
      let length = Int(bytes[end + 8]) << 8 | Int(bytes[end + 9])
      guard start + length <= bytes.count else { return (records, false) }
      records.append(Record(
        isAnswer: number < counts[1],
        type: Int(bytes[end]) << 8 | Int(bytes[end + 1]),
        timeToLive: bytes[(end + 4)..<(end + 8)].reduce(0) { $0 << 8 | UInt32($1) },
        timeToLiveIndex: end + 4,
        data: Data(bytes[start..<start + length])
      ))
      index = start + length
    }
    return (records, true)
  }

  /// A SERVFAIL response to `query`, so the asker fails right away instead of waiting out its timeout.
  public static func serverFailure(for query: Data) -> Data? {
    let bytes = [UInt8](query)
    guard bytes.count >= 12 else { return nil }
    var end = 12
    for _ in 0..<(Int(bytes[4]) << 8 | Int(bytes[5])) {
      guard let nameEnd = skipName(bytes, from: end), nameEnd + 4 <= bytes.count else { return nil }
      end = nameEnd + 4
    }
    var response = Array(bytes[..<end])
    response[2] = 0x80 | bytes[2] & 0x79 // QR, keeping the query's opcode and RD
    response[3] = 0x82 // RA, RCODE 2
    response.replaceSubrange(6..<12, with: [UInt8](repeating: 0, count: 6))
    return Data(response)
  }

  /// The index just past the name starting at `index`, which may end in a compression pointer.
  private static func skipName(_ bytes: [UInt8], from index: Int) -> Int? {
    var index = index
    while index < bytes.count {
      let length = Int(bytes[index])
      if length == 0 { return index + 1 }
      if length & 0xC0 == 0xC0 { return index + 2 }
      index += 1 + length
    }
    return nil
  }

  /// Whether a query goes through the phone rather than to the server it was sent to. Tailnet names and
  /// resolvers the Mac set up for itself stay put: one on this Mac (WARP's 127.0.2.2, NextDNS, dnsmasq)
  /// or one it reaches through a VPN tunnel knows names public DNS would answer wrong. The exception is a
  /// name Tailscale is known to only pass on to an iPhone's hotspot, unless public resolvers are behind the
  /// tunnel too: an exit node is meant to carry those lookups. Any other network's resolver may know names
  /// of its own.
  public static func resolvesThroughPhone(
    _ name: String, server: Data?, phoneReachable: Bool, routes: (Data) -> Bool = VPN.routesThroughTunnel,
    tailscaleDomains: (Data) -> Set<String>? = TailscaleResolver.shared.ownDomains
  ) -> Bool {
    guard phoneReachable, !isTailscaleName(name) else { return false }
    guard let server else { return true }
    // `IPv4Address.isLoopback` only matches 127.0.0.1, and local resolvers listen across 127.0.0.0/8.
    let isLoopback = server.count == 4 ? server.first == 127 : server == Data([UInt8](repeating: 0, count: 15) + [1])
    guard !isLoopback else { return false }
    guard routes(server) else { return true }
    guard !isHandledByTailscale(name), !isName(name, under: localDomains), let domains = tailscaleDomains(server)
    else { return false }
    return !isName(name, under: domains) && !routes(publicResolver)
  }

  /// 1.1.1.1, the first resolver asked through the phone.
  private static let publicResolver = Data([1, 1, 1, 1])

  /// Domains whose names mustn't leave the local network: `arpa` covers `home.arpa` (RFC 8375),
  /// `resolver.arpa` (RFC 9462) and reverse lookups, which include Tailscale's own addresses. The others are
  /// from RFC 6761 and RFC 6762, and `internal`, which is set aside for private use.
  private static let localDomains: Set<String> = ["arpa", "test", "localhost", "invalid", "local", "internal"]

  /// Whether Tailscale's resolver answers or refuses `name` itself in every tailnet: the name it
  /// gives its own address, Tor names, addresses written as names (`10-0-0-1-via-7.tailscale.net`), and
  /// the queries macOS sends to look for Bonjour domains.
  private static func isHandledByTailscale(_ name: String) -> Bool {
    let labels = name.split(separator: ".")
    let browsesBonjour = labels.count > 2 && ["b", "db", "r", "dr", "lb"].contains(labels[0]) && labels[1...2] == ["_dns-sd", "_udp"]
    return browsesBonjour || name == "magicdns.localhost-tailscale-daemon"
      || isName(name, under: ["onion", "tailscale.net"])
  }

  /// Whether `name` is one of the normalized `domains` or inside one.
  private static func isName(_ name: String, under domains: Set<String>) -> Bool {
    domains.contains { name == $0 || name.hasSuffix("." + $0) }
  }

  /// A domain the way `queryName` writes names: lowercased, without the trailing dot.
  static func normalizedDomain(_ domain: String) -> String {
    domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
  }

  /// Names only Tailscale's MagicDNS can answer: tailnet domains and single-label short names.
  public static func isTailscaleName(_ name: String) -> Bool {
    !name.contains(".") || name == "ts.net" || name.hasSuffix(".ts.net") || name.hasSuffix(".beta.tailscale.net")
  }

  /// Sends one query over a connected stream using DNS-over-TCP framing and returns the response.
  public static func exchangeOverTCP(_ fd: Int32, query: Data) throws -> Data {
    guard query.count <= Int(UInt16.max) else { throw LinkError("DNS query too large") }
    try writeAll(fd, Data([UInt8(query.count >> 8), UInt8(query.count & 0xFF)]) + query)
    let header = try readExactly(fd, 2)
    return try readExactly(fd, Int(header[0]) << 8 | Int(header[1]))
  }

  private static func writeAll(_ fd: Int32, _ data: Data) throws {
    var offset = 0
    while offset < data.count {
      let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + offset, data.count - offset) }
      guard written > 0 else { throw LinkError("DNS write: \(String(cString: strerror(errno)))") }
      offset += written
    }
  }

  private static func readExactly(_ fd: Int32, _ count: Int) throws -> Data {
    var data = Data(count: count)
    var offset = 0
    while offset < count {
      let received = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + offset, count - offset) }
      guard received > 0 else { throw LinkError.readFailed(from: "DNS server", result: received) }
      offset += received
    }
    return data
  }
}
