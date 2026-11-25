import Bridge
import Foundation
import os
import Security
import ServiceManagement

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

/// Vends the bridge over the launchd-registered app-group Mach service (ADR 0003) to the appex only (ADR 0004).
final class BridgeListener: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    static let shared = BridgeListener()

    private var listener: NSXPCListener?
    private let endpoint = BridgeEndpoint(service: BridgeService())
    private let requirement: String

    override init() {
        let team = Self.ownTeamIdentifier()
        requirement = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and identifier \"\(BridgeXPCConfig.appexIdentifier)\""
        super.init()
    }

    func start() {
        let agent = SMAppService.agent(plistName: "io.burns.webserial.agent.plist")
        if agent.status != .enabled {
            do {
                try agent.register()
            } catch {
                // Without the agent the appex cannot reach us; M3's UI surfaces this state to the user.
                log.error("launch agent registration failed: \(String(describing: error), privacy: .public)")
            }
        }
        log.notice("launch agent status \(agent.status.rawValue)")

        let listener = NSXPCListener(machServiceName: BridgeXPCConfig.machServiceName())
        listener.delegate = self
        listener.resume()
        self.listener = listener
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        // Evaluated against the peer's audit token on every message; a mismatch invalidates the connection.
        connection.setCodeSigningRequirement(requirement)
        connection.exportedInterface = NSXPCInterface(with: BridgeXPC.self)
        connection.exportedObject = endpoint
        connection.resume()
        return true
    }

    private static func ownTeamIdentifier() -> String {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any],
              let team = dict[kSecCodeInfoTeamIdentifier as String] as? String
        else {
            // ADR 0004: no team identity means no way to validate peers, so refuse to serve at all.
            fatalError("app is not signed with a team identity; XPC peer validation impossible")
        }
        return team
    }
}
