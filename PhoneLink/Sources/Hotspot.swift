import Foundation

/// Reaches the iPhone over its Personal Hotspot, where the phone is the Mac's default router.
public enum Hotspot {
  struct Gateway: Equatable {
    let address: String
    let interface: String
  }

  /// The phone's possible addresses on the hotspot: the classic gateway in 172.20.10.0/28, then the IPv6
  /// default gateway (e.g. `fe80::…%en0`). Either one can fail to answer while the other works.
  static func gatewayAddresses() -> [String] {
    gatewayAddresses(ipv4: gateway(family: "-inet"), ipv6: gateway(family: "-inet6"))
  }

  /// Default routes through anything but a physical interface are ignored: a VPN's `utun` isn't the phone.
  static func gatewayAddresses(ipv4: Gateway?, ipv6: Gateway?) -> [String] {
    var gateways: [Gateway] = []
    if let ipv4, isIPhoneHotspot([ipv4.address]) { gateways.append(ipv4) }
    if let ipv6 { gateways.append(ipv6) }
    return gateways.filter { $0.interface.hasPrefix("en") }.map(\.address)
  }

  /// Whether one of `addresses` is in iOS's 172.20.10.0/28 range. Most iPhone hotspots use it, but
  /// IPv6-only hotspots (CLAT, 192.0.0.0/29) don't, so callers also check for an expensive Wi-Fi path.
  /// An IPv6 gateway alone isn't enough, since it can be any router.
  static func isIPhoneHotspot(_ addresses: [String]) -> Bool {
    addresses.contains { $0.hasPrefix("172.20.10.") }
  }

  private static func gateway(family: String) -> Gateway? {
    (try? run("/sbin/route", ["-n", "get", family, "default"])).flatMap(gateway(fromRoute:))
  }

  /// Reads the output of `route -n get default`.
  static func gateway(fromRoute output: String) -> Gateway? {
    func value(_ key: String) -> String? {
      output.split(separator: "\n")
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .first { $0.hasPrefix(key + ": ") }
        .map { $0.dropFirst(key.count + 2).trimmingCharacters(in: .whitespaces) }
    }
    guard let address = value("gateway"), let interface = value("interface") else { return nil }
    return Gateway(address: address, interface: interface)
  }
}
