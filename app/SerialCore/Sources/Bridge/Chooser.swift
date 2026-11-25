import Foundation
import SerialCore

/// What the user decided in the chooser.
public enum ChooserOutcome: Sendable, Equatable {
    case selected(SerialDevice, GrantLifetime)
    case cancelled
}

public struct ChooserRequest: Sendable, Equatable {
    /// The browser-asserted origin of the requesting page, shown prominently in the chooser.
    public let origin: String
    public let filters: [PortFilter]

    public init(origin: String, filters: [PortFilter]) {
        self.origin = origin
        self.filters = filters
    }
}

/// The capability the popup holds while it shows a chooser: 128 random bits, minted by `ui.chooser.open`.
public struct ChooserToken: Hashable, Sendable, CustomStringConvertible {
    public let raw: String
    public var description: String { raw }

    static func random() -> ChooserToken { ChooserToken(raw: randomHexID()) }
}

/// One row the chooser offers. `id` is opaque and scoped to its session; paths and registry IDs stay native.
public struct ChooserEntry: Sendable, Equatable {
    public let id: String
    public let name: String
    public let detail: String
}

/// One pending `requestPort`, as the extension's popup chooser sees it (ADR 0011). UI-free and confined to its
/// owner (the BridgeService actor). It decides what may be shown and selected:
///
/// - Only devices matching the request's filters are offered, under per-session opaque ids.
/// - The device list is revealed only through a view: opened by the popup for this origin, addressed by a
///   random token, kept alive by polls, expiring after `ttl` without one. Opening again replaces the view.
/// - A selection must name a device from the list last offered to that view, still present and matching the
///   filters, and arrive after `inputGuard` since the view opened, so input aimed at the page cannot grant.
final class ChooserSession {
    struct View {
        let token: ChooserToken
        let openedAt: ContinuousClock.Instant
        var lastSeen: ContinuousClock.Instant
        /// What this view was last shown, by entry id.
        var offered: [String: SerialDevice]
    }

    let request: ChooserRequest
    let inputGuard: Duration
    let ttl: Duration
    private(set) var view: View?
    /// Stable entry ids for the life of the session, so hotplug refreshes keep the popup's selection.
    private var entryIDs: [UInt64: String] = [:]

    init(request: ChooserRequest, inputGuard: Duration, ttl: Duration) {
        self.request = request
        self.inputGuard = inputGuard
        self.ttl = ttl
    }

    /// Opens (or replaces) the view and returns its token and the devices it may show.
    func open(devices: [SerialDevice], now: ContinuousClock.Instant) -> (token: ChooserToken, entries: [ChooserEntry]) {
        var view = View(token: .random(), openedAt: now, lastSeen: now, offered: [:])
        let entries = offer(devices, to: &view)
        self.view = view
        return (view.token, entries)
    }

    /// The current device list for a live view; extends its TTL.
    func refresh(_ token: ChooserToken, devices: [SerialDevice], now: ContinuousClock.Instant) throws(BridgeError) -> [ChooserEntry] {
        var view = try liveView(token, now: now)
        view.lastSeen = now
        let entries = offer(devices, to: &view)
        self.view = view
        return entries
    }

    /// The user's pick, validated against everything the view was offered.
    func select(
        _ token: ChooserToken, entry: String, remember: Bool, devices: [SerialDevice], now: ContinuousClock.Instant
    ) throws(BridgeError) -> ChooserOutcome {
        let view = try liveView(token, now: now)
        guard now - view.openedAt >= inputGuard else {
            throw BridgeError(.invalidStateError, "the chooser was opened too recently")
        }
        guard let device = view.offered[entry] else {
            throw BridgeError(.notFoundError, "that device was not offered")
        }
        guard devices.contains(where: { $0.registryID == device.registryID }), device.matches(request.filters) else {
            throw BridgeError(.notFoundError, "that device is no longer available")
        }
        return .selected(device, remember ? .persistent : .session)
    }

    func owns(_ token: ChooserToken) -> Bool { view?.token == token }

    func expireView(now: ContinuousClock.Instant) {
        if let view, now - view.lastSeen > ttl { self.view = nil }
    }

    private func liveView(_ token: ChooserToken, now: ContinuousClock.Instant) throws(BridgeError) -> View {
        expireView(now: now)
        guard let view, view.token == token else {
            throw BridgeError(.invalidStateError, "the chooser session has ended")
        }
        return view
    }

    private func offer(_ all: [SerialDevice], to view: inout View) -> [ChooserEntry] {
        let shown = all.filter { $0.matches(request.filters) }.sorted { ($0.displayName, $0.path) < ($1.displayName, $1.path) }
        view.offered = [:]
        return shown.map { device in
            let id = entryIDs[device.registryID] ?? randomHexID()
            entryIDs[device.registryID] = id
            view.offered[id] = device
            return ChooserEntry(id: id, name: device.displayName, detail: device.chooserDetail)
        }
    }
}

extension SerialDevice {
    /// Second line of a chooser row: manufacturer, USB IDs and device node ("Silicon Labs · 10C4:EA60 ·
    /// cu.usbserial-0001"), or the full path of a non-USB port, whose name is already its node. Extension UI
    /// only; pages never see it.
    var chooserDetail: String {
        guard let usb else { return path }
        var parts: [String] = []
        if let maker = usb.manufacturer?.trimmingCharacters(in: .whitespaces), !maker.isEmpty { parts.append(maker) }
        parts.append(String(format: "%04X:%04X", usb.vendorID, usb.productID))
        parts.append((path as NSString).lastPathComponent)
        return parts.joined(separator: " · ")
    }
}

func randomHexID() -> String {
    var g = SystemRandomNumberGenerator()
    return (0..<4).map { _ in String(format: "%08x", g.next() as UInt32) }.joined()
}
