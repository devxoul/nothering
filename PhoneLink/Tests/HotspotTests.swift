@testable import PhoneLink
import Testing

@Suite struct HotspotTests {
  private let ipv4 = Hotspot.Gateway(address: "172.20.10.1", interface: "en0")
  private let ipv6 = Hotspot.Gateway(address: "fe80::1%en0", interface: "en0")

  @Test func readsTheGatewayAndInterfaceOfARoute() {
    let output = """
         route to: default
      destination: default
             mask: default
          gateway: 172.20.10.1
        interface: en0
            flags: <UP,GATEWAY,DONE,STATIC,PRCLONING,GLOBAL>
      """
    #expect(Hotspot.gateway(fromRoute: output) == ipv4)
    // A tunnel's default route can have no gateway.
    #expect(Hotspot.gateway(fromRoute: "destination: default\n  interface: utun4") == nil)
  }

  @Test func offersBothGatewaysOfADualStackHotspot() {
    #expect(Hotspot.gatewayAddresses(ipv4: ipv4, ipv6: ipv6) == ["172.20.10.1", "fe80::1%en0"])
  }

  @Test func offersTheIPv6GatewayOfAnIPv6OnlyHotspot() {
    let clat = Hotspot.Gateway(address: "192.0.0.1", interface: "en0")
    #expect(Hotspot.gatewayAddresses(ipv4: clat, ipv6: ipv6) == ["fe80::1%en0"])
  }

  @Test func ignoresAVPNsDefaultRoute() {
    let tunnel = Hotspot.Gateway(address: "fe80::%utun11", interface: "utun11")
    #expect(Hotspot.gatewayAddresses(ipv4: ipv4, ipv6: tunnel) == ["172.20.10.1"])
    #expect(Hotspot.gatewayAddresses(ipv4: nil, ipv6: tunnel).isEmpty)
  }

  @Test func usesTheGatewayWhoseProxyAnswers() throws {
    let probe = try #require(PhoneRoute.checkHotspot(gateways: ["172.20.10.1", "fe80::1%en0"]) { $0 == "fe80::1%en0" })
    #expect(probe.proxyAnswers)
    #expect(probe.isIPhoneHotspot)
    #expect(probe.gateway == "fe80::1%en0")
  }

  @Test func reportsTheHotspotWhenNoProxyAnswers() throws {
    let probe = try #require(PhoneRoute.checkHotspot(gateways: ["172.20.10.1", "fe80::1%en0"]) { _ in false })
    #expect(!probe.proxyAnswers)
    #expect(probe.isIPhoneHotspot)
    #expect(PhoneRoute.checkHotspot(gateways: []) { _ in true } == nil)
  }
}
