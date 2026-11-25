import Foundation
import Observation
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

/// Asks the user to pick a port. Cancelling the calling task dismisses the chooser with `.cancelled`.
public protocol PortChooser: Sendable {
    func choose(_ request: ChooserRequest) async -> ChooserOutcome
}

/// One chooser, as the window shows it. UI-free: the window binds to it and calls `connect`/`cancel`;
/// filtering and the rules for what may be selected live here so they are testable (ADR 0009).
@MainActor @Observable
public final class ChooserSession: Identifiable {
    public let id = UUID()
    public let request: ChooserRequest
    /// Devices matching the request's filters. Devices that do not match are never shown or selectable.
    public private(set) var devices: [SerialDevice] = []
    /// Registry ID of the selected device. Nothing is preselected: the user must pick a row.
    public var selection: UInt64?
    /// "Remember this device": persistent grant instead of one for this session.
    public var remember = false
    public private(set) var outcome: ChooserOutcome?
    /// Connect is ignored until this long after the chooser appeared, so a keystroke or click aimed at the
    /// page when the chooser pops up cannot grant access.
    public let inputGuard: Duration
    public private(set) var shownAt: ContinuousClock.Instant?

    @ObservationIgnored var onResolve: ((ChooserOutcome) -> Void)?

    public init(request: ChooserRequest, inputGuard: Duration = .milliseconds(500)) {
        self.request = request
        self.inputGuard = inputGuard
    }

    /// Host of the requesting origin, for the headline ("example.com wants to connect…").
    public var host: String { URL(string: request.origin)?.host() ?? request.origin }

    public var isGuarding: Bool {
        guard let shownAt else { return true }
        return ContinuousClock.now - shownAt < inputGuard
    }

    public var selectedDevice: SerialDevice? {
        devices.first { $0.registryID == selection }
    }

    public var canConnect: Bool { outcome == nil && selectedDevice != nil && !isGuarding }

    /// Grants the selected device. Returns false (and does nothing) if nothing valid is selected yet or the
    /// input guard is still running.
    @discardableResult
    public func connect() -> Bool {
        guard canConnect, let device = selectedDevice else { return false }
        resolve(.selected(device, remember ? .persistent : .session))
        return true
    }

    public func cancel() {
        resolve(.cancelled)
    }

    func markShown() {
        if shownAt == nil { shownAt = .now }
    }

    func update(_ all: [SerialDevice]) {
        devices = all.filter { $0.matches(request.filters) }.sorted { ($0.displayName, $0.path) < ($1.displayName, $1.path) }
        if selectedDevice == nil { selection = nil }
    }

    private func resolve(_ outcome: ChooserOutcome) {
        guard self.outcome == nil else { return }
        self.outcome = outcome
        onResolve?(outcome)
    }
}

/// Shows and hides chooser windows. Implemented by the app; a test double elsewhere.
@MainActor
public protocol ChooserPresenter: AnyObject {
    func present(_ session: ChooserSession)
    func dismiss(_ session: ChooserSession)
}

/// Runs choosers one at a time (later requests queue), keeps the shown one's device list live, and maps
/// task cancellation (abandoned requests) to dismissal.
@MainActor
public final class ChooserCoordinator: PortChooser {
    private struct Entry {
        let session: ChooserSession
        let continuation: CheckedContinuation<ChooserOutcome, Never>
    }

    private let devices: any DeviceSource
    private weak var presenter: (any ChooserPresenter)?
    private let inputGuard: Duration
    private var queue: [Entry] = []
    private var current: Entry?
    private var observer: UUID?

    public init(devices: any DeviceSource, presenter: any ChooserPresenter, inputGuard: Duration = .milliseconds(500)) {
        self.devices = devices
        self.presenter = presenter
        self.inputGuard = inputGuard
        observer = devices.addObserver { [weak self] in
            Task { @MainActor in self?.refresh() }
        }
    }

    public var currentSession: ChooserSession? { current?.session }

    public func choose(_ request: ChooserRequest) async -> ChooserOutcome {
        let session = ChooserSession(request: request, inputGuard: inputGuard)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                session.onResolve = { [weak self] outcome in self?.finish(session.id, outcome) }
                queue.append(Entry(session: session, continuation: continuation))
                if Task.isCancelled {
                    session.cancel()
                } else {
                    advance()
                }
            }
        } onCancel: {
            Task { @MainActor in session.cancel() }
        }
    }

    /// Cancels every chooser for `origin` (its permission was withdrawn, e.g. exception removed).
    public func cancelAll(origin: String) {
        for entry in [current].compactMap({ $0 }) + queue where entry.session.request.origin == origin {
            entry.session.cancel()
        }
    }

    private func advance() {
        guard current == nil, !queue.isEmpty else { return }
        let next = queue.removeFirst()
        current = next
        next.session.update(devices.devices)
        next.session.markShown()
        presenter?.present(next.session)
    }

    private func finish(_ id: UUID, _ outcome: ChooserOutcome) {
        if let entry = current, entry.session.id == id {
            current = nil
            presenter?.dismiss(entry.session)
            entry.continuation.resume(returning: outcome)
            advance()
        } else if let index = queue.firstIndex(where: { $0.session.id == id }) {
            queue.remove(at: index).continuation.resume(returning: outcome)
        }
    }

    private func refresh() {
        current?.session.update(devices.devices)
    }
}
