import Foundation
import SerialCore

/// The serial devices present right now, with change notifications. Native-only: this list never reaches
/// a page (ADR 0009).
public protocol DeviceSource: AnyObject, Sendable {
    var devices: [SerialDevice] { get }
    /// Calls `handler` on an arbitrary thread after the list changes. Returns a token for `removeObserver`.
    func addObserver(_ handler: @escaping @Sendable () -> Void) -> UUID
    func removeObserver(_ token: UUID)
}

/// Observer bookkeeping shared by the device sources.
private final class Observers: @unchecked Sendable {
    private let lock = NSLock()
    private var handlers: [UUID: @Sendable () -> Void] = [:]

    func add(_ handler: @escaping @Sendable () -> Void) -> UUID {
        let token = UUID()
        lock.withLock { handlers[token] = handler }
        return token
    }

    func remove(_ token: UUID) {
        _ = lock.withLock { handlers.removeValue(forKey: token) }
    }

    func notify() {
        for handler in lock.withLock({ Array(handlers.values) }) { handler() }
    }
}

/// The machine's serial ports, kept current by IOKit hotplug notifications (`DeviceMonitor`).
public final class SystemDevices: DeviceSource, @unchecked Sendable {
    private let observers = Observers()
    private var monitor: DeviceMonitor?

    public init() throws(SerialError) {
        let observers = observers
        monitor = try DeviceMonitor.start { _ in observers.notify() }
    }

    deinit { monitor?.stop() }

    public var devices: [SerialDevice] { monitor?.devices ?? [] }
    public func addObserver(_ handler: @escaping @Sendable () -> Void) -> UUID { observers.add(handler) }
    public func removeObserver(_ token: UUID) { observers.remove(token) }
}

/// A device list set by hand: for tests, and for PTY-backed ports in them.
public final class StaticDevices: DeviceSource, @unchecked Sendable {
    private let observers = Observers()
    private let lock = NSLock()
    private var current: [SerialDevice]

    public init(_ devices: [SerialDevice] = []) {
        current = devices
    }

    public var devices: [SerialDevice] { lock.withLock { current } }

    public func set(_ devices: [SerialDevice]) {
        lock.withLock { current = devices }
        observers.notify()
    }

    public func addObserver(_ handler: @escaping @Sendable () -> Void) -> UUID { observers.add(handler) }
    public func removeObserver(_ token: UUID) { observers.remove(token) }
}

extension SerialDevice {
    /// Web Serial filter matching (https://wicg.github.io/serial/#dfn-match-a-filter): no filters match
    /// everything; otherwise any one filter must match, and a USB filter never matches a non-USB port.
    public func matches(_ filters: [PortFilter]) -> Bool {
        filters.isEmpty || filters.contains { filter in
            guard let usb else { return false }
            return usb.vendorID == filter.vendorID && (filter.productID.map { $0 == usb.productID } ?? true)
        }
    }

    /// Product name from the USB descriptor, else the device node name ("cu.debug-console").
    public var displayName: String {
        if let product = usb?.product?.trimmingCharacters(in: .whitespaces), !product.isEmpty { return product }
        return (path as NSString).lastPathComponent
    }
}
