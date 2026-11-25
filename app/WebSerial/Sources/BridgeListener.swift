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

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        // Evaluated by libxpc against the peer's audit token on every message, before the exported object
        // sees it; a mismatch invalidates the connection. Set before resume() so no message slips past.
        connection.setCodeSigningRequirement(requirement)
        connection.exportedInterface = NSXPCInterface(with: BridgeXPC.self)
        // The pid only labels whose streams these are, for closing a quitting browser's ports; access is
        // decided by the signing requirement above and the browser-asserted origin in each request.
        connection.exportedObject = BridgeEndpoint(service: service, client: ClientID(pid: connection.processIdentifier))
        connection.invalidationHandler = { [pid = connection.processIdentifier] in
            log.info("xpc connection from pid \(pid) ended")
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
