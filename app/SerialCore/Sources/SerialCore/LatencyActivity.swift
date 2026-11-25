import Foundation

/// Holds one process-wide activity assertion while any port is open, opting the app out of App Nap and
/// timer coalescing (ADR 0007 measured 5-6% leeway on the launchd-spawned app; ADR 0008).
final class LatencyActivity: @unchecked Sendable {
    static let shared = LatencyActivity()

    // Idle system sleep stays allowed: a page can hold a port open indefinitely, and keeping the Mac awake
    // for that would be a surprising side effect of an idle tab.
    static let options: ProcessInfo.ActivityOptions = [.userInitiatedAllowingIdleSystemSleep, .latencyCritical]

    private let lock = NSLock()
    private var holders = 0
    private var token: (any NSObjectProtocol)?

    var isActive: Bool { lock.withLock { token != nil } }

    func acquire() {
        lock.withLock {
            holders += 1
            if holders == 1 {
                token = ProcessInfo.processInfo.beginActivity(options: Self.options, reason: "Serial port open")
            }
        }
    }

    func release() {
        lock.withLock {
            precondition(holders > 0, "LatencyActivity released more often than acquired")
            holders -= 1
            if holders == 0, let token {
                ProcessInfo.processInfo.endActivity(token)
                self.token = nil
            }
        }
    }
}
