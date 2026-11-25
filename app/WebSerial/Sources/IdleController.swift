import Bridge
import Darwin
import Foundation
import os

private let log = Logger(subsystem: "io.burns.WebSerial", category: "idle")

/// Keeps the agent's idle cost near zero (ADR 0014): hands freed heap pages back when the bridge goes quiet,
/// and exits once nothing needs the process, so launchd starts it again on the next XPC connection. Driven only
/// by state changes; the one timer exists only while the agent is fully idle and is cancelled by any activity.
@MainActor
final class IdleController {
    /// At least the service's chooserResultRetention (60 s), so no finished requestPort answer is still
    /// waiting to be re-read when the process goes.
    static let grace: Duration = .seconds(60)

    private var policy = IdlePolicy()
    private var timer: DispatchSourceTimer?
    private var service: BridgeService?
    private var listener: BridgeListener?

    /// Begins watching. A fresh agent nobody connects to arms the timer at once.
    func start(service: BridgeService, listener: BridgeListener) {
        self.service = service
        self.listener = listener
        apply(relieve: false)
    }

    nonisolated func activityChanged(_ activity: BridgeActivity) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let relieve = self.policy.update(activity: activity)
                self.apply(relieve: relieve)
            }
        }
    }

    nonisolated func clientsChanged() {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { self.refreshClients() }
        }
    }

    /// Keeps the process while `body` runs (an alert on screen).
    func holding(_ body: () async -> Void) async {
        policy.hold()
        apply(relieve: false)
        await body()
        policy.release()
        apply(relieve: false)
    }

    private func refreshClients() {
        guard let listener else { return }
        let relieve = policy.update(clients: listener.clientCount)
        apply(relieve: relieve)
    }

    private func apply(relieve: Bool) {
        if relieve { Self.relieveMemory() }
        if policy.canExit {
            arm()
        } else if let timer {
            timer.cancel()
            self.timer = nil
        }
    }

    private func arm() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + .seconds(Int(Self.grace.components.seconds)), repeating: .never, leeway: .seconds(5))
        t.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.fire() }
        }
        t.activate()
        timer = t
    }

    private func fire() {
        timer?.cancel()
        timer = nil
        guard policy.canExit, let service, let listener else { return }
        // A client may have connected since the last count reached the main queue; its count is on the way.
        guard listener.closeIfNoClients() else {
            refreshClients()
            return
        }
        Task {
            // Requests already accepted have published their effects; with the listener closed no more arrive.
            let current = await service.activity
            let relieve = policy.update(activity: current)
            guard policy.canExit else {
                listener.reopen()
                apply(relieve: relieve)
                return
            }
            log.notice("idle for \(Self.grace.components.seconds) s with no clients, streams, choosers or session grants; exiting")
            exit(0)
        }
    }

    /// Returns free heap pages to the system; malloc otherwise keeps the last burst's pages dirty.
    nonisolated static func relieveMemory() {
        DispatchQueue.global(qos: .utility).async {
            let bytes = malloc_zone_pressure_relief(nil, 0)
            log.info("returned \(bytes) bytes of free heap to the system")
        }
    }
}
