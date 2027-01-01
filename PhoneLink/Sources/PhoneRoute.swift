import Darwin
import Foundation

/// The current way to reach the phone, cached so each forwarded connection doesn't re-detect it
/// (running `route` per connection is too slow when a browser opens hundreds at once).
public final class PhoneRoute: @unchecked Sendable {
  typealias HotspotProbe = (proxyAnswers: Bool, isIPhoneHotspot: Bool, gateway: String)

  public struct RefreshResult: Sendable {
    public let diagnosis: PhoneLinkDiagnosis.Result
    fileprivate let preferenceRevision: UInt64
  }

  private static let phonePort: UInt16 = 11080
  private let lock = NSLock()
  private var usbDeviceID: Int?
  private var hotspotGateway: String?
  private var storedPreference = PhoneLinkDiagnosis.Preference.auto
  private var preferenceRevision: UInt64 = 0
  /// Number refreshes in the order they start, to tell which one the cached route came from.
  private var startedRefreshes: UInt64 = 0
  private var cachedRefresh: UInt64 = 0
  private var storedIsOnExpensiveWiFi = false
  private let probeUSB: @Sendable () -> (PhoneLinkDiagnosis.USBState, Int?)
  private let probeHotspot: @Sendable () -> HotspotProbe?
  private let connectUSB: @Sendable (Int, UInt16) throws -> Int32

  public convenience init() {
    self.init(probeUSB: { Self.checkUSB() }, probeHotspot: { Self.checkHotspot() })
  }

  init(
    probeUSB: @escaping @Sendable () -> (PhoneLinkDiagnosis.USBState, Int?),
    probeHotspot: @escaping @Sendable () -> HotspotProbe?,
    connectUSB: @escaping @Sendable (Int, UInt16) throws -> Int32 = {
      try USBMux.connect(deviceID: $0, port: $1)
    }
  ) {
    self.probeUSB = probeUSB
    self.probeHotspot = probeHotspot
    self.connectUSB = connectUSB
  }

  public var preference: PhoneLinkDiagnosis.Preference {
    get { lock.withLock { storedPreference } }
    set {
      lock.withLock {
        guard storedPreference != newValue else { return }
        storedPreference = newValue
        preferenceRevision &+= 1
        usbDeviceID = nil
        hotspotGateway = nil
      }
    }
  }

  public var isOnExpensiveWiFi: Bool {
    get { lock.withLock { storedIsOnExpensiveWiFi } }
    set { lock.withLock { storedIsOnExpensiveWiFi = newValue } }
  }

  @discardableResult
  public func refresh() -> RefreshResult? {
    let (preference, revision, number) = lock.withLock {
      startedRefreshes &+= 1
      return (storedPreference, preferenceRevision, startedRefreshes)
    }
    let (usb, deviceID) = preference == .hotspot ? (.notFound, nil) : probeUSB()
    let shouldProbeHotspot = preference != .usb && !usb.answers
    let hotspotProbe = shouldProbeHotspot ? probeHotspot() : nil
    return lock.withLock {
      guard revision == preferenceRevision else { return nil }
      let hotspot = hotspotProbe.map {
        PhoneLinkDiagnosis.hotspot(
          proxyAnswers: $0.proxyAnswers,
          isIPhoneHotspot: $0.isIPhoneHotspot,
          isOnExpensiveWiFi: storedIsOnExpensiveWiFi
        )
      } ?? .notFound
      let diagnosis = PhoneLinkDiagnosis.evaluate(preference: preference, usb: usb, hotspot: hotspot)
      // Refreshes overlap, so a slow miss can end after a newer refresh already found the phone.
      if number > cachedRefresh {
        cachedRefresh = number
        usbDeviceID = diagnosis.link == .usb ? deviceID : nil
        hotspotGateway = diagnosis.link == .hotspot ? hotspotProbe?.gateway : nil
      }
      return RefreshResult(diagnosis: diagnosis, preferenceRevision: revision)
    }
  }

  public func isCurrent(_ result: RefreshResult) -> Bool {
    lock.withLock { result.preferenceRevision == preferenceRevision }
  }

  private static func checkUSB() -> (PhoneLinkDiagnosis.USBState, Int?) {
    do {
      let (deviceID, answers) = try USBMux.findDevice(answeringOn: Self.phonePort)
      return (.found(proxyAnswers: answers), deviceID)
    } catch let error as LinkError where error.kind == .noUSBDevice {
      return (.notFound, nil)
    } catch {
      return (.unavailable, nil)
    }
  }

  /// The hotspot gateway where the phone's proxy answers, or the preferred one if neither does.
  public static func hotspotGateway() -> String? {
    checkHotspot()?.gateway
  }

  private static func checkHotspot() -> HotspotProbe? {
    checkHotspot(gateways: Hotspot.gatewayAddresses()) { gateway in
      guard let fd = try? TCP.connect(host: gateway, port: Self.phonePort, timeout: 1) else { return false }
      close(fd)
      return true
    }
  }

  /// Picks the first gateway whose proxy answers.
  static func checkHotspot(gateways: [String], proxyAnswers: (String) -> Bool) -> HotspotProbe? {
    guard let first = gateways.first else { return nil }
    let answering = gateways.first(where: proxyAnswers)
    return (answering != nil, Hotspot.isIPhoneHotspot(gateways), answering ?? first)
  }

  public func connect() throws -> Int32 {
    do {
      return try connectUsingCache()
    } catch {
      if refresh() == nil, case (nil, nil) = cachedRoute {
        refresh()
      }
      return try connectUsingCache()
    }
  }

  var cachedRoute: (deviceID: Int?, gateway: String?) {
    lock.withLock { (usbDeviceID, hotspotGateway) }
  }

  private func connectUsingCache() throws -> Int32 {
    let (deviceID, gateway) = cachedRoute
    if let deviceID {
      return try connectUSB(deviceID, Self.phonePort)
    }
    if let gateway {
      return try TCP.connect(host: gateway, port: Self.phonePort, timeout: 3)
    }
    throw LinkError("iPhone not connected")
  }
}

private extension PhoneLinkDiagnosis.USBState {
  var answers: Bool {
    if case .found(proxyAnswers: true) = self { true } else { false }
  }
}
