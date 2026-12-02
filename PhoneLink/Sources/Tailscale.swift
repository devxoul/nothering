import Foundation

public enum Tailscale {
  /// Tailscale's network extension, standalone (`io.tailscale.ipn.macsys…`) or App Store build.
  public static func isTailscaleApp(_ signingIdentifier: String) -> Bool {
    signingIdentifier.lowercased().hasPrefix("io.tailscale.ipn.")
  }
}
