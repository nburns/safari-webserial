import Foundation
import IOKit
import IOKit.serial

/// Tracks serial devices as they appear and disappear (IOKit first-match and terminated notifications).
/// The handler runs on the monitor's queue, never concurrently with itself, for changes after `start`;
/// `devices` is the matching snapshot. A started monitor stays alive until `stop()`.
public final class DeviceMonitor: @unchecked Sendable {
    public enum Event: Sendable, Equatable {
        case connected(SerialDevice)
        case disconnected(SerialDevice)
    }

    private let queue: DispatchQueue
    private let handler: @Sendable (Event) -> Void
    private let lock = NSLock()
    // Guarded by `lock`: read from any thread, written on `queue`.
    private var known: [UInt64: SerialDevice] = [:]
    private var stopped = false
    // Confined to `queue`.
    private var notificationPort: IONotificationPortRef?
    private var iterators: [io_iterator_t] = []

    private init(queue: DispatchQueue, handler: @escaping @Sendable (Event) -> Void) {
        self.queue = queue
        self.handler = handler
    }

    /// Starts monitoring. Devices already present are in `devices` and are not reported as events. Must not
    /// be called on `queue`.
    public static func start(
        queue: DispatchQueue = DispatchQueue(label: "io.burns.webserial.devices"),
        handler: @escaping @Sendable (Event) -> Void
    ) throws(SerialError) -> DeviceMonitor {
        dispatchPrecondition(condition: .notOnQueue(queue))
        let monitor = DeviceMonitor(queue: queue, handler: handler)
        let result: Result<Void, SerialError> = queue.sync {
            do throws(SerialError) {
                try monitor.arm()
                return .success(())
            } catch {
                monitor.disarm()
                return .failure(error)
            }
        }
        try result.get()
        return monitor
    }

    /// Current devices, sorted by path.
    public var devices: [SerialDevice] {
        lock.withLock { known.values.sorted { $0.path < $1.path } }
    }

    /// Stops notifications. Safe to call from the handler, and more than once; no event is delivered after
    /// it returns.
    public func stop() {
        let first = lock.withLock {
            defer { stopped = true }
            return !stopped
        }
        guard first else { return }
        queue.async { self.disarm() }
    }

    private func arm() throws(SerialError) {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            throw SerialError(.unknown, "IONotificationPortCreate failed")
        }
        notificationPort = port
        IONotificationPortSetDispatchQueue(port, queue)
        // The monitor is retained for as long as notifications are armed; disarm() releases it.
        let context = Unmanaged.passRetained(self).toOpaque()
        for (type, callback) in [(kIOFirstMatchNotification, Self.matched), (kIOTerminatedNotification, Self.terminated)] {
            var iterator: io_iterator_t = 0
            let status = IOServiceAddMatchingNotification(
                port, type, IOServiceMatching(kIOSerialBSDServiceValue), callback, context, &iterator)
            guard status == KERN_SUCCESS else {
                throw SerialError(.unknown, "IOServiceAddMatchingNotification failed: \(Registry.describe(status))")
            }
            iterators.append(iterator)
        }
        // Draining both iterators arms them; the first yields the devices already present.
        let present = Registry.devices(in: iterators[0])
        lock.withLock {
            for device in present { known[device.registryID] = device }
        }
        while case let service = IOIteratorNext(iterators[1]), service != 0 { IOObjectRelease(service) }
    }

    private func disarm() {
        let wasArmed = notificationPort != nil
        for iterator in iterators { IOObjectRelease(iterator) }
        iterators.removeAll()
        if let port = notificationPort { IONotificationPortDestroy(port) }
        notificationPort = nil
        if wasArmed { Unmanaged.passUnretained(self).release() }
    }

    private func deliver(_ event: Event) {
        let live = lock.withLock {
            guard !stopped else { return false }
            switch event {
            case let .connected(device): known[device.registryID] = device
            case let .disconnected(device): known[device.registryID] = nil
            }
            return true
        }
        if live { handler(event) }
    }

    private func handleMatched(_ iterator: io_iterator_t) {
        for device in Registry.devices(in: iterator) { deliver(.connected(device)) }
    }

    private func handleTerminated(_ iterator: io_iterator_t) {
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            // A terminated entry has lost its parents, so it is looked up by the ID recorded at match time.
            guard let id = Registry.registryID(service),
                  let device = lock.withLock({ known[id] })
            else { continue }
            deliver(.disconnected(device))
        }
    }

    private static let matched: IOServiceMatchingCallback = { context, iterator in
        guard let context else { return }
        Unmanaged<DeviceMonitor>.fromOpaque(context).takeUnretainedValue().handleMatched(iterator)
    }

    private static let terminated: IOServiceMatchingCallback = { context, iterator in
        guard let context else { return }
        Unmanaged<DeviceMonitor>.fromOpaque(context).takeUnretainedValue().handleTerminated(iterator)
    }
}
