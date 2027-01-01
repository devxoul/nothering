import Darwin
import Foundation

/// Numeric local IP addresses, without IPv6 scopes.
public enum LocalAddress {
  /// Every address on this device's interfaces, or nil if they can't be read.
  public static func current() -> Set<String>? {
    var interfaces: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
    defer { freeifaddrs(interfaces) }
    return Set(sequence(first: first, next: { $0.pointee.ifa_next }).compactMap { entry in
      entry.pointee.ifa_addr.flatMap { string(from: $0) }
    })
  }

  /// The local address of a connected IP socket; nil for anything else, such as a Unix socket.
  static func of(socket fd: Int32) -> String? {
    var storage = sockaddr_storage()
    var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
    return withUnsafeMutablePointer(to: &storage) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
        getsockname(fd, address, &length) == 0 ? string(from: address) : nil
      }
    }
  }

  private static func string(from address: UnsafePointer<sockaddr>) -> String? {
    let size: Int
    switch Int32(address.pointee.sa_family) {
    case AF_INET: size = MemoryLayout<sockaddr_in>.size
    case AF_INET6: size = MemoryLayout<sockaddr_in6>.size
    default: return nil
    }
    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
    guard getnameinfo(address, socklen_t(size), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else {
      return nil
    }
    return String(cString: host).split(separator: "%").first.map(String.init)
  }
}
