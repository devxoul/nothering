import Foundation
import ProxyCore
import Synchronization
import Testing

@Suite struct BlockingWorkersTests {
  @Test func leavesTheGlobalQueueFreeWhileItsThreadsAreBlocked() {
    let workers = BlockingWorkers(maximumThreads: 64, maximumWait: 60)
    let gate = DispatchSemaphore(value: 0)
    defer { for _ in 0..<300 { gate.signal() } }
    // Enough to use up every thread of the global queue.
    for _ in 0..<300 { workers.run { gate.wait() } }

    let probe = DispatchSemaphore(value: 0)
    DispatchQueue.global().async { probe.signal() }
    #expect(probe.wait(timeout: .now() + 5) == .success)
  }

  @Test func runsEveryJobWithoutExceedingItsThreads() {
    let workers = BlockingWorkers(maximumThreads: 4, maximumWait: 60)
    let running = Mutex((now: 0, peak: 0))
    let allBusy = DispatchSemaphore(value: 0)
    let gate = DispatchSemaphore(value: 0)
    let finished = DispatchGroup()
    for _ in 0..<40 {
      finished.enter()
      workers.run {
        running.withLock { $0.now += 1; $0.peak = max($0.peak, $0.now) }
        allBusy.signal()
        gate.wait()
        running.withLock { $0.now -= 1 }
        finished.leave()
      }
    }
    for _ in 0..<4 { #expect(allBusy.wait(timeout: .now() + 5) == .success) }
    for _ in 0..<40 { gate.signal() }
    #expect(finished.wait(timeout: .now() + 5) == .success)
    #expect(running.withLock { $0.peak } == 4)
  }

  @Test func expiresJobsThatWaitedTooLong() {
    let time = Mutex<TimeInterval>(0)
    let workers = BlockingWorkers(maximumThreads: 1, maximumWait: 3, now: { time.withLock { $0 } })
    let started = DispatchSemaphore(value: 0)
    let gate = DispatchSemaphore(value: 0)
    let finished = DispatchGroup()
    let results = Mutex<[String]>([])
    workers.run { started.signal(); gate.wait() }
    #expect(started.wait(timeout: .now() + 5) == .success)

    for (name, queuedAt) in [("old", 1.0), ("recent", 2.0)] {
      time.withLock { $0 = queuedAt }
      finished.enter()
      workers.run {
        results.withLock { $0.append("\(name) ran") }
        finished.leave()
      } expired: {
        results.withLock { $0.append("\(name) expired") }
        finished.leave()
      }
    }
    time.withLock { $0 = 5 }
    gate.signal()
    #expect(finished.wait(timeout: .now() + 5) == .success)
    #expect(results.withLock { $0 } == ["old expired", "recent ran"])
  }
}
