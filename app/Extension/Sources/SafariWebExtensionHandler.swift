import Foundation
import os
import SafariServices

// Thin relay (ADR 0001): native-messaging JSON in, same JSON to the app over XPC, the app's reply back out.
// No protocol logic beyond reading `id` to address a relay-failure reply; the app validates everything.

private let log = Logger(subsystem: "io.burns.WebSerialExtension", category: "relay")

/// Upper bound on what is forwarded; the app enforces its own, smaller limit.
private let maxForwardBytes = 32 * 1024 * 1024
private let retryDelay: DispatchTimeInterval = .milliseconds(250)

// NSXPCConnection is thread-safe but not Sendable; `current` is only touched under `lock`.
private final class AppConnection: @unchecked Sendable {
    static let shared = AppConnection()

    private let lock = NSLock()
    private var current: NSXPCConnection?

    private func connection() -> NSXPCConnection {
        lock.withLock {
            if let current { return current }
            let c = NSXPCConnection(machServiceName: BridgeXPCConfig.machServiceName(), options: [])
            c.remoteObjectInterface = NSXPCInterface(with: BridgeXPC.self)
            c.invalidationHandler = { [weak self, weak c] in
                if let c { self?.drop(c) }
            }
            c.resume()
            current = c
            return c
        }
    }

    private func drop(_ c: NSXPCConnection) {
        lock.withLock {
            if current === c { current = nil }
        }
    }

    /// Requests are idempotent by protocol design, so one resend after a connection failure (app restart,
    /// launchd spawn) is safe.
    func send(_ request: Data, retries: Int = 1, completion: @escaping @Sendable (Result<Data, Error>) -> Void) {
        let c = connection()
        let proxy = c.remoteObjectProxyWithErrorHandler { [weak self] error in
            self?.drop(c)
            c.invalidate()
            guard retries > 0, let self else {
                completion(.failure(error))
                return
            }
            log.notice("xpc error, retrying: \(String(describing: error), privacy: .public)")
            DispatchQueue.global().asyncAfter(deadline: .now() + retryDelay) {
                self.send(request, retries: retries - 1, completion: completion)
            }
        }
        guard let bridge = proxy as? BridgeXPC else {
            completion(.failure(CocoaError(.featureUnsupported)))
            return
        }
        bridge.handle(request) { completion(.success($0)) }
    }
}

final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        nonisolated(unsafe) let context = context
        let message = (context.inputItems.first as? NSExtensionItem)?.userInfo?[SFExtensionMessageKey]
        let id = requestID(message)
        // The extension only accepts replies of its own protocol version; echoing the request's keeps a relay
        // failure a typed, final error instead of a dropped reply and a timeout.
        let version = protocolVersion(message)

        let complete: @Sendable (Any) -> Void = { reply in
            nonisolated(unsafe) let reply = reply
            let item = NSExtensionItem()
            item.userInfo = [SFExtensionMessageKey: reply]
            context.completeRequest(returningItems: [item])
        }
        let fail: @Sendable (String) -> Void = { reason in
            log.error("relay failure for request \(id ?? 0): \(reason, privacy: .public)")
            guard let id else {
                // Unaddressable; the extension times the request out.
                context.completeRequest(returningItems: [])
                return
            }
            complete(["v": version, "id": id, "type": "error", "error": ["name": "NetworkError", "message": reason]])
        }

        guard let message, JSONSerialization.isValidJSONObject(message),
              // Escaped slashes would grow base64 payloads past the app's size cap (up to 2x for 0xFF data).
              let data = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes])
        else {
            fail("message is not a JSON object")
            return
        }
        guard data.count <= maxForwardBytes else {
            fail("message too large")
            return
        }
        let started = DispatchTime.now()
        log.info("request \(id ?? 0) in: \(data.count) bytes")
        AppConnection.shared.send(data) { result in
            switch result {
            case let .success(replyData):
                let ms = (DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000
                log.info("request \(id ?? 0) out: \(replyData.count) bytes after \(ms) ms")
                guard let reply = try? JSONSerialization.jsonObject(with: replyData) else {
                    fail("app reply is not JSON")
                    return
                }
                complete(reply)
            case let .failure(error):
                fail("WebSerial app unavailable (is it disabled in Login Items?): \(error.localizedDescription)")
            }
        }
    }

    private func protocolVersion(_ message: Any?) -> Int {
        guard let n = (message as? [String: Any])?["v"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              !CFNumberIsFloatType(n)
        else { return 0 }
        return n.intValue
    }

    private func requestID(_ message: Any?) -> Int? {
        guard let n = (message as? [String: Any])?["id"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              !CFNumberIsFloatType(n), n.int64Value >= 1
        else { return nil }
        return n.intValue
    }
}
