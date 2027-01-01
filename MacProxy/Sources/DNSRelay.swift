import Darwin
import Foundation
import Network
import NetworkExtension
import os
import PhoneLink
import ProxyCore

/// Answers DNS queries captured by the DNS proxy. Public names are resolved through the phone (tethered
/// DNS is what carriers block first), over HTTPS or else TCP, falling over between public resolvers
/// because a network can block any one of them; tailnet names, queries to a resolver on this Mac or behind a
/// VPN tunnel (Cloudflare WARP, Tailscale split DNS), and everything while the phone is unreachable, go
/// to the query's original server as usual.
enum DNSRelay {
  /// The ones with a URL are asked over HTTPS, the others over TCP.
  private static let resolvers = ResolverFailover([
    "https://1.1.1.1/dns-query", "https://8.8.8.8/dns-query", "1.1.1.1", "8.8.8.8", "9.9.9.9",
  ])
  private static let cache = DNSCache()
  /// An asker retries after a few seconds, so older queries expire.
  private static let workers = BlockingWorkers(maximumThreads: 64, maximumWait: 3)

  static func handle(
    _ flow: NEAppProxyUDPFlow, forwarderPort: UInt16, https: DNSOverHTTPS, reachability: PhoneReachability, logger: Logger
  ) {
    flow.open(withLocalFlowEndpoint: nil) { error in
      if let error {
        logger.error("DNS flow open failed: \(error.localizedDescription, privacy: .public)")
        return
      }
      readQueries(flow, forwarderPort: forwarderPort, https: https, reachability: reachability, logger: logger)
    }
  }

  private static func readQueries(
    _ flow: NEAppProxyUDPFlow, forwarderPort: UInt16, https: DNSOverHTTPS, reachability: PhoneReachability, logger: Logger
  ) {
    flow.readDatagrams { datagrams, error in
      guard error == nil, let datagrams, !datagrams.isEmpty else {
        flow.closeReadWithError(nil)
        flow.closeWriteWithError(nil)
        return
      }
      for (query, server) in datagrams {
        workers.run {
          let viaPhone = DNS.resolvesThroughPhone(
            DNS.queryName(query) ?? "", server: server.addressData, phoneReachable: reachability.isReachable
          )
          let response = viaPhone
            ? resolveViaPhone(
              query, server: server, forwarderPort: forwarderPort, https: https, reachability: reachability, logger: logger
            )
            : resolveDirectly(query, server: server, logger: logger)
          guard let response else { return }
          flow.writeDatagrams([(response, server)]) { _ in }
        }
      }
      readQueries(flow, forwarderPort: forwarderPort, https: https, reachability: reachability, logger: logger)
    }
  }

  private static func resolveDirectly(_ query: Data, server: Network.NWEndpoint, logger: Logger) -> Data? {
    do {
      guard case let .hostPort(host, port) = server else { return nil }
      return try exchangeOverUDP(query, host: host.addressString, port: port.rawValue)
    } catch {
      logger.error("DNS \(DNS.queryName(query) ?? "?", privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
      return nil
    }
  }

  private static func resolveViaPhone(
    _ query: Data, server: Network.NWEndpoint, forwarderPort: UInt16, https: DNSOverHTTPS,
    reachability: PhoneReachability, logger: Logger
  ) -> Data? {
    if let cached = cache.response(to: query) { return cached }
    let name = DNS.queryName(query)
    let answer = resolvers.answer(isBypassing: UpstreamHealth.phone.shouldBypass) { resolver -> Data? in
      do {
        let answer = if let url = URL(string: resolver), url.scheme == "https" {
          try https.exchange(query, resolver: url)
        } else {
          try exchangeThroughPhone(query, resolver: resolver, forwarderPort: forwarderPort)
        }
        cache.store(answer, for: query)
        if let name {
          ResolvedNames.phone.record(DNS.answerAddresses(answer), for: name)
        }
        return answer
      } catch {
        logger.error("DNS \(name ?? "?", privacy: .public) via \(resolver, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
        return nil
      }
    } directly: {
      resolveDirectly(query, server: server, logger: logger)
    }
    if let answer { return answer }
    // With the link down, stay silent: the asker retries, and by then the phone counts as unreachable
    // and the retry goes direct. A SERVFAIL would end the lookup instead.
    guard isPhoneAnswering(forwarderPort: forwarderPort) else {
      reachability.linkDidClose()
      return nil
    }
    return DNS.serverFailure(for: query)
  }

  private static func exchangeThroughPhone(_ query: Data, resolver: String, forwarderPort: UInt16) throws -> Data {
    let fd = try TCP.connect(host: "127.0.0.1", port: forwarderPort)
    defer { close(fd) }
    // A blocked resolver never replies to CONNECT, so don't let it hold up the next one.
    TCP.setReceiveTimeout(fd, seconds: 2)
    try SOCKS5.connect(fd, host: resolver, port: 53)
    TCP.setReceiveTimeout(fd, seconds: 5)
    return try DNS.exchangeOverTCP(fd, query: query)
  }

  private static func isPhoneAnswering(forwarderPort: UInt16) -> Bool {
    guard let fd = try? TCP.connect(host: "127.0.0.1", port: forwarderPort) else { return false }
    defer { close(fd) }
    TCP.setReceiveTimeout(fd, seconds: 2)
    return (try? SOCKS5.greet(fd)) != nil
  }

  private static func exchangeOverUDP(_ query: Data, host: String, port: UInt16) throws -> Data {
    var hints = addrinfo()
    hints.ai_socktype = SOCK_DGRAM
    hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV
    var result: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, String(port), &hints, &result) == 0, let info = result else {
      throw LinkError("DNS server address \(host) is invalid")
    }
    defer { freeaddrinfo(result) }
    let fd = socket(info.pointee.ai_family, SOCK_DGRAM, IPPROTO_UDP)
    guard fd >= 0 else { throw LinkError("DNS socket: \(String(cString: strerror(errno)))") }
    defer { close(fd) }
    TCP.setReceiveTimeout(fd, seconds: 3)
    // A connected socket keeps the reply "outbound" for the sandbox; recv on an unconnected one is denied.
    guard connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 else {
      throw LinkError("DNS connect: \(String(cString: strerror(errno)))")
    }
    let sent = query.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
    guard sent == query.count else { throw LinkError("DNS send: \(String(cString: strerror(errno)))") }
    var response = [UInt8](repeating: 0, count: 65535)
    let received = recv(fd, &response, response.count, 0)
    guard received > 0 else { throw LinkError("DNS receive: \(String(cString: strerror(errno)))") }
    return Data(response[0..<received])
  }
}

extension ResolvedNames {
  /// What the phone's DNS answered, which is how the phone resolves a name sent to it.
  static let phone = ResolvedNames()
}

extension Network.NWEndpoint {
  /// The raw IPv4 or IPv6 address, or nil for a name.
  var addressData: Data? {
    guard case let .hostPort(host, _) = self else { return nil }
    return host.addressData
  }
}

extension Network.NWEndpoint.Host {
  /// The raw IPv4 or IPv6 address, or nil for a name.
  var addressData: Data? {
    switch self {
    case let .ipv4(address): address.rawValue
    case let .ipv6(address): address.rawValue
    default: nil
    }
  }

  /// The host as a string usable with getaddrinfo, keeping any IPv6 scope (e.g. `fe80::1%en0`).
  var addressString: String {
    switch self {
    case let .name(name, _): name
    case let .ipv4(address): "\(address)"
    case let .ipv6(address): "\(address)"
    @unknown default: "\(self)"
    }
  }
}
