import AppKit
import os
import SafariServices

// M0 SPIKE: measurement relay to the app's XPC listener. M1 replaces this with the real validated relay.
private let log = Logger(subsystem: "io.burns.WebSerialExtension", category: "spike")
private let processStartedAt = Date().timeIntervalSince1970 * 1000
nonisolated(unsafe) private var requestCount = 0
private let lock = NSLock()
nonisolated(unsafe) private var connection: NSXPCConnection?

private func currentConnection() -> NSXPCConnection {
    lock.lock()
    defer { lock.unlock() }
    if let connection { return connection }
    let c = NSXPCConnection(machServiceName: SpikeConfig.machServiceName(), options: [])
    c.remoteObjectInterface = NSXPCInterface(with: SpikeXPC.self)
    c.invalidationHandler = {
        lock.lock()
        connection = nil
        lock.unlock()
    }
    c.resume()
    connection = c
    return c
}

private func dropConnection(_ c: NSXPCConnection) {
    lock.lock()
    if connection === c { connection = nil }
    lock.unlock()
    c.invalidate()
}

private var containingAppURL: URL {
    Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
}

/// Calls the app over XPC, launching it via NSWorkspace on first failure.
private func withApp(attempt: Int = 0, _ body: @escaping @Sendable (SpikeXPC) -> Void, failed: @escaping @Sendable (String) -> Void) {
    let c = currentConnection()
    let proxy = c.remoteObjectProxyWithErrorHandler { error in
        dropConnection(c)
        log.notice("spike xpc error attempt=\(attempt) \(String(describing: error), privacy: .public)")
        if attempt == 0 {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            config.addsToRecentItems = false
            NSWorkspace.shared.openApplication(at: containingAppURL, configuration: config) { app, err in
                log.notice("spike launch app pid=\(app?.processIdentifier ?? -1) err=\(String(describing: err), privacy: .public)")
                if let err {
                    failed("launch failed: \(err)")
                    return
                }
                withApp(attempt: 1, body, failed: failed)
            }
        } else if attempt < 50 {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
                withApp(attempt: attempt + 1, body, failed: failed)
            }
        } else {
            failed("xpc unavailable: \(error)")
        }
    }
    guard let spike = proxy as? SpikeXPC else {
        failed("proxy type mismatch")
        return
    }
    body(spike)
}

final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        lock.lock()
        requestCount += 1
        let count = requestCount
        lock.unlock()

        let message = (context.inputItems.first as? NSExtensionItem)?.userInfo?[SFExtensionMessageKey] as? [String: Any]
        let id = message?["id"] ?? NSNull()
        nonisolated(unsafe) let base: [String: Any] = ["id": id, "pid": Int(getpid()), "startedAt": processStartedAt, "count": count]

        nonisolated(unsafe) let ctx = context
        let reply: @Sendable ([String: Any]) -> Void = { extra in
            nonisolated(unsafe) let extra = extra
            let item = NSExtensionItem()
            item.userInfo = [SFExtensionMessageKey: base.merging(extra) { _, new in new }]
            ctx.completeRequest(returningItems: [item])
        }

        switch message?["op"] as? String {
        case "info":
            reply([:])
        case "log":
            log.notice("spike ext-log pid=\(getpid()) count=\(count) \(message?["data"] as? String ?? "", privacy: .public)")
            reply([:])
        case "sleep":
            // Long-poll probe: does Safari keep a native request (and its port) open while the reply is pending?
            let ms = Int(message?["data"] as? String ?? "") ?? 0
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(ms)) { reply(["slept": ms]) }
        case "local":
            reply(["data": message?["data"] as? String ?? ""])
        case "xpc":
            guard let b64 = message?["data"] as? String, let data = Data(base64Encoded: b64) else {
                reply(["error": "bad data"])
                return
            }
            withApp({ app in
                app.echo(data) { out in reply(["data": out.base64EncodedString()]) }
            }, failed: { reason in reply(["error": reason]) })
        case "hello":
            withApp({ app in
                app.hello { pid in reply(["appPid": Int(pid)]) }
            }, failed: { reason in reply(["error": reason]) })
        default:
            reply(["error": "unknown op"])
        }
    }
}
