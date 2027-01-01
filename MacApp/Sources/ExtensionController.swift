import AppKit
import Foundation
import NetworkExtension
import Observation
import PhoneLink
import SystemExtensions

/// Installs the proxy system extension and turns the transparent proxy configuration on and off.
@MainActor
@Observable
final class ExtensionController: NSObject {
  static let extensionIdentifier = "\(Bundle.main.bundleIdentifier ?? "app.nothering.mac").proxy"
  /// The legacy Extensions pane ID still resolves to Login Items & Extensions; `extension-points` scrolls to
  /// Extensions with the By Category tab selected.
  static let approvalSettingsURL = URL(string: "x-apple.systempreferences:com.apple.ExtensionsPreferences?extension-points")!
  private static let hasTurnedOnKey = "hasTurnedOn"

  enum Status {
    case off, on, turningOn, turningOff, removingExtension, error(String)

    var title: String {
      switch self {
      case .off: String(localized: "Off")
      case .on: String(localized: "On")
      case .turningOn: String(localized: "Turning on…")
      case .turningOff: String(localized: "Turning off…")
      case .removingExtension: String(localized: "Removing extension…")
      case let .error(message): String(localized: "Error: \(message)")
      }
    }

    var isError: Bool {
      if case .error = self { true } else { false }
    }
  }

  private(set) var status = Status.off
  private(set) var isRunning = false
  private(set) var isExtensionInstalled = false
  /// Whether macOS holds the extension until the user allows it in System Settings.
  private(set) var needsApproval = false
  /// Whether capture has been on before, so the user already allowed the proxy configurations macOS asks about.
  private(set) var hasTurnedOn = UserDefaults.standard.bool(forKey: hasTurnedOnKey) {
    didSet { UserDefaults.standard.set(hasTurnedOn, forKey: Self.hasTurnedOnKey) }
  }
  private var manager: NETransparentProxyManager?
  private var loading: Task<Void, Never>?
  /// Every request saves the same configurations, so overlapping ones could undo each other.
  private let requests = CaptureRequests()
  private var removalRequest: ObjectIdentifier?
  private var propertiesRequest: ObjectIdentifier?
  private var isWatchingApproval = false

  override init() {
    super.init()
    NotificationCenter.default.addObserver(forName: .NEVPNStatusDidChange, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.refreshStatus() }
    }
    loading = Task { await load() }
  }

  func installExtension() {
    let request = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: Self.extensionIdentifier, queue: .main)
    request.delegate = self
    OSSystemExtensionManager.shared.submitRequest(request)
  }

  /// Turns capture off, deletes both proxy configurations, and uninstalls the system extension.
  func removeExtension() async {
    // A second uninstall request would replace the first, whose failure would then end the removal too early.
    guard !requests.isRemoving else { return }
    try? await requests.remove {
      await self.loading?.value
      self.status = .removingExtension
      try await self.deleteConfigurations()
    }.value
    let request = OSSystemExtensionRequest.deactivationRequest(forExtensionWithIdentifier: Self.extensionIdentifier, queue: .main)
    request.delegate = self
    removalRequest = ObjectIdentifier(request)
    OSSystemExtensionManager.shared.submitRequest(request)
  }

  private func deleteConfigurations() async throws {
    manager?.connection.stopVPNTunnel()
    try? await manager?.removeFromPreferences()
    manager = nil
    let dnsProxy = NEDNSProxyManager.shared()
    try? await dnsProxy.loadFromPreferences()
    try await dnsProxy.removeFromPreferences()
  }

  private func removalFinished(needsRestart: Bool = false) {
    removalRequest = nil
    requests.removalFinished(needsRestart: needsRestart)
  }

  /// Looks up the extension's state without activating it, so launching never triggers the system's approval alert.
  /// An already approved extension is re-activated to pick up a newer bundled version, which macOS does silently.
  func checkExtension() {
    let request = OSSystemExtensionRequest.propertiesRequest(forExtensionWithIdentifier: Self.extensionIdentifier, queue: .main)
    request.delegate = self
    propertiesRequest = ObjectIdentifier(request)
    OSSystemExtensionManager.shared.submitRequest(request)
  }

  /// Starts approval: activates the extension if it was never submitted (macOS then asks for approval),
  /// otherwise opens the Login Items & Extensions pane with step-by-step instructions beside it.
  func approveExtension() {
    if needsApproval {
      openApprovalSettings()
    } else {
      installExtension()
    }
  }

  private func openApprovalSettings() {
    ApprovalGuide.openSettings()
    ApprovalGuide.show()
    // Approving an extension that was already waiting doesn't call back any request, so watch for it.
    guard !isWatchingApproval else { return }
    isWatchingApproval = true
    checkExtension()
  }

  private func foundProperties(_ properties: [OSSystemExtensionProperties]) {
    if requests.extensionFound(isUninstalling: properties.map(\.isUninstalling)) {
      manager?.connection.stopVPNTunnel()
      requests.discard {
        await self.loading?.value
        defer { self.refreshStatus() }
        try await self.deleteConfigurations()
      }
    }
    let current = properties.filter { !$0.isUninstalling }
    if current.contains(where: \.isEnabled) {
      requests.extensionActivated()
      let wasApproving = needsApproval || isWatchingApproval
      isWatchingApproval = false
      needsApproval = false
      guard !isExtensionInstalled else { return }
      if wasApproving {
        isExtensionInstalled = true
        ApprovalGuide.close(approved: true)
      } else {
        installExtension()
      }
    } else {
      needsApproval = current.contains(where: \.isAwaitingUserApproval)
      if isWatchingApproval {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.checkExtension() }
      }
    }
  }

  func toggle() async {
    if isRunning {
      turnOff()
    } else {
      await turnOn()
    }
  }

  func turnOff() {
    manager?.connection.stopVPNTunnel()
    requests.turnOff {
      // While the saved configuration is still loading, there was no tunnel to stop above.
      await self.loading?.value
      self.manager?.connection.stopVPNTunnel()
      try await self.setDNSProxyEnabled(false)
    }
  }

  /// Turns capture off when the iPhone goes away, including a turn-on that is still saving. Leaves it alone
  /// when it's already off.
  func turnOffAutomatically() {
    guard isRunning || requests.isTurningOn else { return }
    turnOff()
  }

  /// A DNS proxy has no start/stop; it runs whenever its (system-wide, single) configuration is enabled.
  private func setDNSProxyEnabled(_ enabled: Bool) async throws {
    let manager = NEDNSProxyManager.shared()
    try await manager.loadFromPreferences()
    // Turning off has nothing to disable before the first turn-on, and saving would create a configuration.
    guard enabled || manager.providerProtocol != nil else { return }
    let configuration = NEDNSProxyProviderProtocol()
    configuration.providerBundleIdentifier = Self.extensionIdentifier
    manager.providerProtocol = configuration
    manager.localizedDescription = "Nothering DNS"
    manager.isEnabled = enabled
    try await manager.saveToPreferences()
  }

  /// Turns capture on for the auto turn-on option. Skipped until the user has turned it on by hand once,
  /// since the first time macOS asks to allow the proxy configurations.
  func turnOnAutomatically() async {
    guard hasTurnedOn, !requests.isTurningOn else { return }
    await turnOn(isAutomatic: true)
  }

  func turnOn(isAutomatic: Bool = false) async {
    do {
      try await requests.turnOn(isAutomatic: isAutomatic) { () -> NETransparentProxyManager? in
        // Waiting for the saved configuration keeps an early turn-on from saving a duplicate one.
        await self.loading?.value
        if isAutomatic, self.isRunning { return nil }
        let manager = try await self.configuredManager()
        // macOS ignores a start while the previous session is still stopping. Waiting here instead of in `start`
        // lets a newer turn-off still replace this request.
        let deadline = ContinuousClock.now + .seconds(30)
        while manager.connection.status == .disconnecting, ContinuousClock.now < deadline {
          try await Task.sleep(for: .milliseconds(250))
        }
        return manager
      } start: { manager in
        try manager.connection.startVPNTunnel()
        try await self.setDNSProxyEnabled(true)
      }.value
    } catch {
      status = .error(error.localizedDescription)
    }
  }

  private func load() async {
    let managers = (try? await NETransparentProxyManager.loadAllFromPreferences()) ?? []
    for stale in managers where Self.providerIdentifier(of: stale) != Self.extensionIdentifier {
      try? await stale.removeFromPreferences()
    }
    manager = managers.first { Self.providerIdentifier(of: $0) == Self.extensionIdentifier }
    refreshStatus()
  }

  private static func providerIdentifier(of manager: NETransparentProxyManager) -> String? {
    (manager.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier
  }

  private func configuredManager() async throws -> NETransparentProxyManager {
    let manager = manager ?? NETransparentProxyManager()
    let configuration = NETunnelProviderProtocol()
    configuration.providerBundleIdentifier = Self.extensionIdentifier
    configuration.serverAddress = "iPhone"
    manager.protocolConfiguration = configuration
    manager.localizedDescription = "Nothering"
    manager.isEnabled = true
    try await manager.saveToPreferences()
    try await manager.loadFromPreferences()
    self.manager = manager
    return manager
  }

  private func refreshStatus() {
    let connectionStatus = manager?.connection.status ?? .invalid
    isRunning = connectionStatus == .connected || connectionStatus == .connecting
    switch connectionStatus {
    case .connected:
      status = .on
      hasTurnedOn = true
    case .connecting: status = .turningOn
    case .disconnecting: status = .turningOff
    default: if !status.isError { status = .off }
    }
  }
}

extension ExtensionController: OSSystemExtensionRequestDelegate {
  nonisolated func request(
    _ request: OSSystemExtensionRequest,
    actionForReplacingExtension existing: OSSystemExtensionProperties,
    withExtension ext: OSSystemExtensionProperties
  ) -> OSSystemExtensionRequest.ReplacementAction {
    .replace
  }

  nonisolated func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
    Task { @MainActor in
      needsApproval = true
      openApprovalSettings()
    }
  }

  nonisolated func request(_ request: OSSystemExtensionRequest, foundProperties properties: [OSSystemExtensionProperties]) {
    Task { @MainActor in foundProperties(properties) }
  }

  nonisolated func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
    let id = ObjectIdentifier(request)
    Task { @MainActor in
      guard id != propertiesRequest else { return }
      let isRemoval = id == removalRequest
      isExtensionInstalled = !isRemoval && result == .completed
      if isRemoval { removalFinished(needsRestart: result == .willCompleteAfterReboot) }
      if isExtensionInstalled { requests.extensionActivated() }
      needsApproval = false
      isWatchingApproval = false
      refreshStatus()
      ApprovalGuide.close(approved: isExtensionInstalled)
    }
  }

  nonisolated func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
    let id = ObjectIdentifier(request)
    Task { @MainActor in
      guard id != propertiesRequest else {
        requests.lookupCompleted()
        return
      }
      // A failed removal leaves the extension installed.
      isExtensionInstalled = requests.isRemoving
      if id == removalRequest { removalFinished() }
      isWatchingApproval = false
      needsApproval = false
      status = .error(error.localizedDescription)
      ApprovalGuide.close(approved: false)
    }
  }
}
