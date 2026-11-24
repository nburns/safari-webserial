// M0 SPIKE: throwaway XPC listener + push trigger for validating ADR 0001 topology. Replaced in M1.
import AppKit
import Foundation
import os
import SafariServices
import ServiceManagement
import Security

private let log = Logger(subsystem: "io.burns.WebSerial", category: "spike")

final class SpikeXPCService: NSObject, SpikeXPC, @unchecked Sendable {
    func echo(_ data: Data, reply: @escaping @Sendable (Data) -> Void) {
        reply(data)
    }

    func hello(reply: @escaping @Sendable (Int32) -> Void) {
        reply(getpid())
    }
}

final class SpikeXPCListener: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    static let shared = SpikeXPCListener()

    private var listener: NSXPCListener?
    private let service = SpikeXPCService()
    private let requirement: String

    override init() {
        let team = Self.ownTeamIdentifier()
        let allowed = "io.burns.WebSerialExtension"
        requirement = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and identifier \"\(allowed)\""
        super.init()
    }

    func start() {
        let agent = SMAppService.agent(plistName: "io.burns.webserial.agent.plist")
        if agent.status != .enabled {
            do {
                try agent.register()
            } catch {
                log.error("spike agent register failed: \(String(describing: error), privacy: .public)")
            }
        }
        let launchedBy = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] ?? "<none>"
        log.notice("spike agent status=\(agent.status.rawValue) XPC_SERVICE_NAME=\(launchedBy, privacy: .public)")

        let name = SpikeConfig.machServiceName()
        let listener = NSXPCListener(machServiceName: name)
        listener.delegate = self
        listener.resume()
        self.listener = listener
        log.notice("spike listener on \(name, privacy: .public) req=\(self.requirement, privacy: .public)")

        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("io.burns.webserial.spike.push"), object: nil, queue: .main
        ) { note in
            if let bench = note.userInfo?["bench"] as? String, bench.hasPrefix("flood:") {
                Self.flood(spec: bench)
                return
            }
            var info: [String: Any] = ["sentAt": Date().timeIntervalSince1970 * 1000]
            if let bench = note.userInfo?["bench"] as? String { info["bench"] = bench }
            SFSafariApplication.dispatchMessage(
                withName: "spike-push", toExtensionWithIdentifier: "io.burns.WebSerialExtension",
                userInfo: info
            ) { error in
                log.notice("spike push dispatched error=\(String(describing: error), privacy: .public)")
            }
        }
    }

    /// "flood:<bytes>:<count>": sends count chunks back to back, each after the previous dispatch completes.
    private static func flood(spec: String) {
        let parts = spec.split(separator: ":")
        guard parts.count == 3, let size = Int(parts[1]), let count = Int(parts[2]), count > 0 else {
            log.error("spike bad flood spec \(spec, privacy: .public)")
            return
        }
        let chunk = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }).base64EncodedString()
        @Sendable func send(_ i: Int) {
            guard i < count else { return }
            let info: [String: Any] = ["flood": "\(i)/\(count)", "data": chunk, "sentAt": Date().timeIntervalSince1970 * 1000]
            SFSafariApplication.dispatchMessage(
                withName: "spike-flood", toExtensionWithIdentifier: "io.burns.WebSerialExtension", userInfo: info
            ) { error in
                if let error {
                    log.error("spike flood \(i) failed: \(String(describing: error), privacy: .public)")
                    return
                }
                send(i + 1)
            }
        }
        send(0)
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        log.notice("spike connection from pid \(connection.processIdentifier)")
        // Checked against the peer's audit token on every message; a mismatch invalidates the connection.
        connection.setCodeSigningRequirement(requirement)
        connection.exportedInterface = NSXPCInterface(with: SpikeXPC.self)
        connection.exportedObject = service
        connection.invalidationHandler = { log.notice("spike connection invalidated") }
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
            fatalError("spike: app is not signed with a team identity; XPC peer validation impossible")
        }
        return team
    }
}
