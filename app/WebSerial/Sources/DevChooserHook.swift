#if WEBSERIAL_DEV
import Bridge
import Foundation
import os

/// DEV BUILDS ONLY (WEBSERIAL_DEV=1; compiled out of release builds). Answers the popup chooser unattended for
/// end-to-end tests: `defaults write io.burns.WebSerial WSDevChooserAutoSelect <path|first|cancel>` (optionally
/// `WSDevChooserRemember -bool true`); `defaults delete io.burns.WebSerial WSDevChooserAutoSelect` turns it off.
/// It acts through the same `ui.chooser.*` requests the popup sends, after the input guard, so every native
/// check on the way to a grant still runs.
enum DevChooserHook {
    private static let log = Logger(subsystem: "io.burns.WebSerial", category: "dev")

    /// Set once the service exists; requests arrive only after that.
    final class Pending: @unchecked Sendable {
        private let lock = NSLock()
        private var _service: BridgeService?

        var service: BridgeService? {
            get { lock.withLock { _service } }
            set { lock.withLock { _service = newValue } }
        }

        func answer(_ origin: String) {
            guard let service, let choice = UserDefaults.standard.string(forKey: "WSDevChooserAutoSelect") else { return }
            let remember = UserDefaults.standard.bool(forKey: "WSDevChooserRemember")
            log.fault("DEV BUILD: auto-answering chooser for \(origin, privacy: .public) with \(choice, privacy: .public)")
            Task { await DevChooserHook.answer(origin: origin, choice: choice, remember: remember, service: service) }
        }
    }

    /// Retries a few times: the popup opening the same chooser replaces this hook's view (one viewer at a time).
    private static func answer(origin: String, choice: String, remember: Bool, service: BridgeService) async {
        for _ in 0..<5 {
            guard let opened = await send(service, "ui.chooser.open", ["origin": origin]),
                  let session = opened["session"] as? String, let devices = opened["devices"] as? [[String: String]],
                  let guardMs = opened["guardMs"] as? Int
            else { return }
            try? await Task.sleep(for: .milliseconds(guardMs + 300))
            let name = (choice as NSString).lastPathComponent
            let device = choice == "first" ? devices.first : devices.first { $0["detail"]?.hasSuffix(name) == true }
            guard choice != "cancel", let id = device?["device"] else {
                _ = await send(service, "ui.chooser.cancel", ["session": session])
                return
            }
            if await send(service, "ui.chooser.select", ["session": session, "device": id, "remember": remember]) != nil { return }
        }
    }

    private static func send(_ service: BridgeService, _ type: String, _ body: [String: Any]) async -> [String: Any]? {
        let message: [String: Any] = ["v": BridgeProtocol.version, "id": 1, "type": type, "body": body]
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { return nil }
        let raw: Data = await service.handle(data)
        let reply = try? JSONSerialization.jsonObject(with: raw) as? [String: Any]
        if let error = reply?["error"] { log.error("DEV BUILD: \(type, privacy: .public) failed: \(String(describing: error), privacy: .public)") }
        return reply?["body"] as? [String: Any]
    }
}
#endif
