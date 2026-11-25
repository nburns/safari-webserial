import Bridge
import Foundation
import os
import Security

private let log = Logger(subsystem: "io.burns.WebSerial", category: "bridge")

private final class BridgeEndpoint: NSObject, BridgeXPC {
    private let service: BridgeService

    init(service: BridgeService) {
        self.service = service
    }

    func handle(_ request: Data, reply: @escaping @Sendable (Data) -> Void) {
        let service = service
        Task { reply(await service.handle(request)) }
    }
}

/// Vends the bridge over the launchd-registered app-group Mach service (ADR 0003) to the appex only
/// (ADR 0004). Peers that fail the code-signing requirement never reach the endpoint.
final class BridgeListener: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let listener: NSXPCListener
    private let endpoint: BridgeEndpoint
    private let requirement: String

    init(service: BridgeService) {
        // ADR 0004: no team identity means no way to validate peers, so refuse to serve at all.
        guard let team = CodeIdentity.ownTeamIdentifier() else {
            fatalError("app is not signed with a team identity; XPC peer validation impossible")
        }
        requirement = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and identifier \"\(BridgeXPCConfig.appexIdentifier)\""
        endpoint = BridgeEndpoint(service: service)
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
        connection.exportedObject = endpoint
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
