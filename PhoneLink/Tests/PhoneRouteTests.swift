import Dispatch
@testable import PhoneLink
import Synchronization
import Testing

@Suite struct PhoneRouteTests {
  @Test func dropsAnOlderHotspotProbeAfterSelectingUSB() async throws {
    let hotspotStarted = DispatchSemaphore(value: 0)
    let finishHotspot = DispatchSemaphore(value: 0)
    let route = PhoneRoute(
      probeUSB: { (.found(proxyAnswers: true), 7) },
      probeHotspot: {
        hotspotStarted.signal()
        guard finishHotspot.wait(timeout: .now() + 5) == .success else {
          return nil
        }
        return (true, true, "hotspot")
      }
    )
    route.preference = .hotspot
    let lateProbe = Task.detached { route.refresh() }
    try #require(await waitForProbe(hotspotStarted))

    route.preference = .usb
    let current = route.refresh()
    finishHotspot.signal()
    let late = await lateProbe.value

    #expect(current?.diagnosis.link == .usb)
    #expect(late == nil)
    #expect(route.cachedRoute.deviceID == 7)
    #expect(route.cachedRoute.gateway == nil)
  }

  @Test func clearsCachedRouteAndInvalidatesPublishedResultsWhenPreferenceChanges() throws {
    let route = PhoneRoute(
      probeUSB: { (.notFound, nil) },
      probeHotspot: { (true, true, "hotspot") }
    )
    route.preference = .hotspot
    let previous = try #require(route.refresh())
    #expect(route.cachedRoute.gateway == "hotspot")
    #expect(route.isCurrent(previous))

    route.preference = .usb
    #expect(route.cachedRoute.gateway == nil)
    #expect(!route.isCurrent(previous))
    #expect(route.refresh()?.diagnosis.link == PhoneLinkDiagnosis.Transport.none)

    route.preference = .hotspot
    #expect(!route.isCurrent(previous))
  }

  @Test func retriesUSBWhenTheHotspotProbeIsInvalidatedBeforeUSBIsCached() async throws {
    let hotspotStarted = DispatchSemaphore(value: 0)
    let finishHotspot = DispatchSemaphore(value: 0)
    let usbStarted = DispatchSemaphore(value: 0)
    let finishUSB = DispatchSemaphore(value: 0)
    let firstUSBProbe = Mutex(true)
    let route = PhoneRoute(
      probeUSB: {
        let isFirstProbe = firstUSBProbe.withLock { first in
          defer { first = false }
          return first
        }
        if isFirstProbe {
          usbStarted.signal()
          guard finishUSB.wait(timeout: .now() + 5) == .success else { return (.notFound, nil) }
        }
        return (.found(proxyAnswers: true), 7)
      },
      probeHotspot: {
        hotspotStarted.signal()
        guard finishHotspot.wait(timeout: .now() + 5) == .success else { return nil }
        return (true, true, "hotspot")
      },
      connectUSB: { deviceID, _ in Int32(deviceID) }
    )
    defer {
      finishHotspot.signal()
      finishUSB.signal()
    }
    route.preference = .hotspot
    let connection = Task.detached { try route.connect() }
    try #require(await waitForProbe(hotspotStarted))

    route.preference = .usb
    let usbRefresh = Task.detached { route.refresh() }
    try #require(await waitForProbe(usbStarted))
    finishHotspot.signal()
    let connectionResult = await connection.result
    finishUSB.signal()
    _ = await usbRefresh.value

    #expect(try connectionResult.get() == 7)
  }

  @Test func usesTheLatestExpensiveWiFiFlagAfterProbingTheHotspot() async throws {
    let hotspotStarted = DispatchSemaphore(value: 0)
    let finishHotspot = DispatchSemaphore(value: 0)
    let route = PhoneRoute(
      probeUSB: { (.notFound, nil) },
      probeHotspot: {
        hotspotStarted.signal()
        guard finishHotspot.wait(timeout: .now() + 5) == .success else { return nil }
        return (false, false, "hotspot")
      }
    )
    defer { finishHotspot.signal() }
    route.preference = .hotspot
    let refresh = Task.detached { route.refresh() }
    try #require(await waitForProbe(hotspotStarted))

    route.isOnExpensiveWiFi = true
    finishHotspot.signal()
    let result = try #require(await refresh.value)

    #expect(result.diagnosis.detected == .hotspot)
    #expect(result.diagnosis.hint == "Open Nothering on your iPhone and tap Start Proxy")
  }
}

private func waitForProbe(_ started: DispatchSemaphore) async -> Bool {
  await withCheckedContinuation { continuation in
    DispatchQueue.global().async {
      continuation.resume(returning: started.wait(timeout: .now() + 5) == .success)
    }
  }
}
