import Foundation
import Network
import Observation
import PhoneLink
import ProxyCore

/// Owns the link to the iPhone and serves it on 127.0.0.1:11080 for the proxy extension,
/// which is sandboxed and can't reach usbmux or pick a link itself.
@MainActor
@Observable
final class PhoneForwarder {
  enum Link: String, Sendable {
    case usb = "USB"
    case hotspot = "Hotspot"
    case none = "Not connected"

    var title: String {
      Bundle.main.localizedString(forKey: rawValue, value: rawValue, table: nil)
    }
  }

  /// Which link to use; `auto` prefers USB and falls back to the hotspot.
  enum Preference: String, CaseIterable, Sendable {
    case auto = "Auto"
    case usb = "USB"
    case hotspot = "Hotspot"

    var title: String {
      Bundle.main.localizedString(forKey: rawValue, value: rawValue, table: nil)
    }
  }

  private static let preferenceKey = "linkPreference"
  private static let autoTurnOnKey = "autoTurnOn"

  static let port: UInt16 = 11080

  /// The link whose Nothering proxy answers; `.none` until the phone's proxy is reachable.
  private(set) var link = Link.none
  /// How the iPhone itself is attached, whether or not its proxy is running.
  private(set) var detected = Link.none
  /// The next thing the user should do when the proxy isn't reachable, e.g. "Tap Start Proxy on your iPhone".
  private(set) var hint: String?
  private(set) var error: String?
  private(set) var stats = LocalForwarder.Stats()
  /// Whether the iPhone's proxy went away without the user stopping it, e.g. its app was swiped
  /// away or killed by iOS. Cleared once the proxy answers again.
  var phoneProxyQuit: Bool { quitDetector.hasQuit }

  func dismissPhoneProxyQuit() {
    quitDetector.dismiss()
  }
  var preference = Preference(rawValue: UserDefaults.standard.string(forKey: preferenceKey) ?? "") ?? .auto {
    didSet {
      UserDefaults.standard.set(preference.rawValue, forKey: Self.preferenceKey)
      route.preference = preference.diagnosisPreference
      autoTurnOnDetector.modeChanged(now: ProcessInfo.processInfo.systemUptime)
      refreshLink()
    }
  }
  var autoTurnOn = UserDefaults.standard.bool(forKey: autoTurnOnKey) {
    didSet {
      UserDefaults.standard.set(autoTurnOn, forKey: Self.autoTurnOnKey)
      autoTurnOnDetector.setEnabled(autoTurnOn, now: ProcessInfo.processInfo.systemUptime)
    }
  }
  /// Called with `true` when the iPhone's proxy becomes reachable and `false` when it has been gone
  /// for a minute, while `autoTurnOn` is set. Fires only on transitions, so a manual toggle sticks until
  /// the next one.
  @ObservationIgnored var onAutoTurnOn: ((Bool) -> Void)?
  private var forwarder: LocalForwarder?
  private var monitor: Timer?
  private var statsTimer: Timer?
  private let route = PhoneRoute()
  private let pathMonitor = NWPathMonitor()
  private let events = PhoneEventListener()
  private var quitDetector = PhoneQuitDetector()
  private var autoTurnOnDetector = AutoTurnOnDetector()

  func start() {
    route.preference = preference.diagnosisPreference
    autoTurnOnDetector.setEnabled(autoTurnOn, now: ProcessInfo.processInfo.systemUptime)
    let route = route
    let forwarder = LocalForwarder(port: Self.port) { try route.connect() }
    do {
      _ = try forwarder.start()
      self.forwarder = forwarder
    } catch {
      self.error = String(localized: "Forwarder: \(error.localizedDescription)")
    }
    refreshLink()
    // The iPhone turns its proxy off after 15 seconds without a new connection, so leave room for missed probes.
    monitor = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.forwarder?.closeOrphanedRelays()
        self?.refreshLink()
      }
    }
    statsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, let forwarder = self.forwarder else { return }
        self.stats = forwarder.currentStats()
      }
    }
    pathMonitor.pathUpdateHandler = { [weak self, route] path in
      // macOS marks an iPhone's Personal Hotspot as expensive, which identifies it even on IPv6-only
      // hotspots that hand out no 172.20.10.x address.
      route.isOnExpensiveWiFi = path.isExpensive && path.usesInterfaceType(.wifi)
      Task { @MainActor in
        self?.forwarder?.closeOrphanedRelays()
        self?.refreshLink()
      }
    }
    pathMonitor.start(queue: .global())
  }

  /// Re-detects the link. Probing the hotspot also serves as the keepalive iOS needs to not drop
  /// idle hotspot clients while the phone is locked.
  private func refreshLink() {
    let route = route
    let startedAt = ProcessInfo.processInfo.systemUptime
    Task.detached {
      guard let result = route.refresh() else { return }
      await MainActor.run {
        guard route.isCurrent(result), self.autoTurnOnDetector.accept(startedAt: startedAt) else { return }
        let previousLink = self.link
        let link = result.diagnosis.link.forwarderLink
        self.link = link
        self.detected = result.diagnosis.detected.forwarderLink
        self.hint = result.diagnosis.hint.map { Bundle.main.localizedString(forKey: $0, value: $0, table: nil) }
        self.trackPhoneProxy(previousLink: previousLink)
        self.updateAutoTurnOn(refreshStartedAt: startedAt)
      }
    }
  }

  private func updateAutoTurnOn(refreshStartedAt startedAt: TimeInterval) {
    let action = autoTurnOnDetector.refreshed(
      isReachable: link != .none,
      startedAt: startedAt,
      now: ProcessInfo.processInfo.systemUptime
    )
    switch action {
    case .turnOn: onAutoTurnOn?(true)
    case .turnOff: onAutoTurnOn?(false)
    case .checkAgain, nil: break
    }
  }

  private func trackPhoneProxy(previousLink: Link) {
    quitDetector.linkChanged(
      wasReachable: previousLink != .none,
      isReachable: link != .none,
      isPhoneAttached: detected != .none
    )
    // Moves the stream off a link that's gone or no longer selected. Its `.closed` refreshes again,
    // which opens the replacement on the current link.
    if link != previousLink {
      events.stop()
    }
    guard link != .none else { return }
    let route = route
    events.listen(connect: { try route.connect() }) { [weak self] update in
      // The main queue keeps updates in order, so an old stream's events never land after the
      // `.opened` of its replacement.
      DispatchQueue.main.async {
        MainActor.assumeIsolated { self?.handle(update) }
      }
    }
  }

  private func handle(_ update: PhoneEventListener.Update) {
    quitDetector.handle(update)
    if update == .closed {
      refreshLink()
    }
  }
}

private extension PhoneForwarder.Preference {
  var diagnosisPreference: PhoneLinkDiagnosis.Preference {
    switch self {
    case .auto: .auto
    case .usb: .usb
    case .hotspot: .hotspot
    }
  }
}

private extension PhoneLinkDiagnosis.Transport {
  var forwarderLink: PhoneForwarder.Link {
    switch self {
    case .none: .none
    case .usb: .usb
    case .hotspot: .hotspot
    }
  }
}
