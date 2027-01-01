import Foundation

/// Runs blocking network calls on threads of its own. On the global dispatch queue, enough stalled calls
/// use up every thread, and then the check that would notice the phone is back can't run either.
public final class BlockingWorkers: @unchecked Sendable {
  private struct Job {
    let queuedAt: TimeInterval
    let work: () -> Void
    let expired: () -> Void
  }

  private let condition = NSCondition()
  private let maximumThreads: Int
  private let maximumWait: TimeInterval
  private let now: @Sendable () -> TimeInterval
  private var jobs: [Job] = []
  private var threads = 0
  private var idleThreads = 0

  /// A job that waited longer than `maximumWait` seconds for a thread expires instead of running: whoever
  /// asked has given up by then.
  public init(
    maximumThreads: Int, maximumWait: TimeInterval,
    now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
  ) {
    self.maximumThreads = maximumThreads
    self.maximumWait = maximumWait
    self.now = now
  }

  /// Calls either `work` or `expired`, on one of the threads.
  public func run(_ work: @escaping () -> Void, expired: @escaping () -> Void = {}) {
    condition.withLock {
      jobs.append(Job(queuedAt: now(), work: work, expired: expired))
      if idleThreads >= jobs.count {
        condition.signal()
      } else if threads < maximumThreads {
        threads += 1
        Thread.detachNewThread { [self] in loop() }
      }
    }
  }

  private func loop() {
    while let job = next() {
      autoreleasepool {
        now() - job.queuedAt > maximumWait ? job.expired() : job.work()
      }
    }
  }

  /// Waits for a job, or returns nil to end the thread after 10 seconds without one.
  private func next() -> Job? {
    condition.withLock {
      while jobs.isEmpty {
        idleThreads += 1
        let isSignaled = condition.wait(until: Date(timeIntervalSinceNow: 10))
        idleThreads -= 1
        if !isSignaled, jobs.isEmpty {
          threads -= 1
          return nil
        }
      }
      return jobs.removeFirst()
    }
  }
}
