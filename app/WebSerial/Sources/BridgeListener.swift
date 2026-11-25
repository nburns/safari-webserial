import Bridge
import Foundation
import os
import Security

private let log = Logger(subsystem: "io.burns.WebSerial", category: "bridge")

/// One per connection, so requests are attributed to the appex process (one per browser) they came from.
private final class BridgeEndpoint: NSObject, BridgeXPC {
    private let service: BridgeService
    private let client: ClientID

    init(service: BridgeService, client: ClientID) {
        self.service = service
        self.client = client
    }

    func handle(_ request: Data, reply: @escaping @Sendable (Data) -> Void) {
        let service = service
        let client = client
        Task { reply(await service.handle(request, client: client)) }
    }
}

/// Vends the bridge over the launchd-registered app-group Mach service (ADR 0003) to the appex only
/// (ADR 0004). Peers that fail the code-signing requirement never reach the endpoint.
final class BridgeListener: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let listener: NSXPCListener
    private let service: BridgeService
    private let requirement: String
    private let lock = NSLock()
    // Guarded by `lock`.
    private var clients = 0
    private var closed = false
    /// Called on an XPC queue after every change to `clientCount` (ADR 0014). Notifications from different
    /// connections' queues can arrive in any order, so the receiver reads the count rather than being told it.
    var clientsChanged: (@Sendable () -> Void)?

    var clientCount: Int { lock.withLock { clients } }

    init(service: BridgeService) {
        // ADR 0004: no team identity means no way to validate peers, so refuse to serve at all.
        guard let team = CodeIdentity.ownTeamIdentifier() else {
            fatalError("app is not signed with a team identity; XPC peer validation impossible")
        }
        requirement = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and identifier \"\(BridgeXPCConfig.appexIdentifier)\""
        self.service = service
        listener = NSXPCListener(machServiceName: BridgeXPCConfig.machServiceName())
        super.init()
        listener.delegate = self
    }

    func start() {
        listener.resume()
        log.notice("listening on \(BridgeXPCConfig.machServiceName(), privacy: .public)")
    }

    /// Stops accepting connections if none is open, so the agent can exit without dropping a request it
    /// accepted. Returns false when a client is connected; `reopen()` undoes a successful close.
    func closeIfNoClients() -> Bool {
        lock.withLock {
            guard clients == 0 else { return false }
            closed = true
            return true
        }
    }

    func reopen() {
        lock.withLock { closed = false }
    }

    /// Counts a new client unless the listener is closed; checked and counted at once so a close cannot slip
    /// between them.
    private func admit() -> Bool {
        guard lock.withLock({ () -> Bool in
            guard !closed else { return false }
            clients += 1
            return true
        }) else { return false }
        clientsChanged?()
        return true
    }

    private func leave() {
        lock.withLock { clients -= 1 }
        clientsChanged?()
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        // Exiting (ADR 0014): a refused peer resends once after 250 ms, which reaches the next instance.
        guard admit() else { return false }
        // Evaluated by libxpc against the peer's audit token on every message, before the exported object
        // sees it; a mismatch invalidates the connection. Set before resume() so no message slips past.
        connection.setCodeSigningRequirement(requirement)
        connection.exportedInterface = NSXPCInterface(with: BridgeXPC.self)
        // The pid only labels whose streams these are, for closing a quitting browser's ports; access is
        // decided by the signing requirement above and the browser-asserted origin in each request.
        connection.exportedObject = BridgeEndpoint(service: service, client: ClientID(pid: connection.processIdentifier))
        connection.invalidationHandler = { [weak self, pid = connection.processIdentifier] in
            log.info("xpc connection from pid \(pid) ended")
            self?.leave()
        }
        connection.resume()
        return true
    }
}

enum CodeIdentity {
    /// The team ID in this process's own signature, or nil when unsigned or ad-hoc signed.
    static func ownTeamIdentifier() -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any]
        else { return nil }
        return dict[kSecCodeInfoTeamIdentifier as String] as? String
    }
}
