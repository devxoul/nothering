import Foundation
import PhoneLink
import Testing

@Suite struct VPNTests {
  @Test func keepsTailscalesOwnConnectionsOffTheTunnel() {
    let routed = Data([143, 204, 1, 45])
    // With an exit node every address routes through Tailscale, but its own DERP and control-plane
    // connections still have to be able to fall back to the phone.
    #expect(!VPN.staysOnTunnel(routed, from: "io.tailscale.ipn.macsys.network-extension") { _ in true })
    #expect(VPN.staysOnTunnel(routed, from: "com.google.Chrome") { _ in true })
    #expect(!VPN.staysOnTunnel(routed, from: "com.google.Chrome") { _ in false })
  }

  @Test(arguments: [("utun4", true), ("ipsec0", true), ("ppp0", false), ("en0", false), ("lo0", false)])
  func classifiesTunnelInterfaces(name: String, isTunnel: Bool) {
    #expect(VPN.isTunnelInterface(name) == isTunnel)
  }

  @Test func doesNotRouteLoopbackThroughATunnel() {
    #expect(!VPN.routesThroughTunnel(Data([127, 0, 0, 1])))
    #expect(!VPN.routesThroughTunnel(Data([127, 0, 2, 2])))
    #expect(!VPN.routesThroughTunnel(Data([UInt8](repeating: 0, count: 15) + [1])))
  }
}
