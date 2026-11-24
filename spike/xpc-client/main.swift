// M0 SPIKE: XPC test client. Signed variously by build.sh to act as the appex (positive control) or a foreign client.
import AppKit
import Foundation

let args = CommandLine.arguments
guard args.count >= 3 else {
    FileHandle.standardError.write(Data("usage: client <mach-service> hello|echo <bytes> <iterations> [app-to-launch]\n".utf8))
    exit(64)
}
let service = args[1]
let mode = args[2]
let launchPath = mode == "echo" ? (args.count > 5 ? args[5] : nil) : (args.count > 3 ? args[3] : nil)

func connect() -> NSXPCConnection {
    let c = NSXPCConnection(machServiceName: service, options: [])
    c.remoteObjectInterface = NSXPCInterface(with: SpikeXPC.self)
    c.resume()
    return c
}

func call(_ c: NSXPCConnection, _ body: (SpikeXPC, DispatchSemaphore) -> Void) -> Error? {
    let sem = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var failure: Error?
    let proxy = c.remoteObjectProxyWithErrorHandler { error in
        failure = error
        sem.signal()
    } as! SpikeXPC
    body(proxy, sem)
    if sem.wait(timeout: .now() + 10) == .timedOut { return NSError(domain: "spike", code: 1, userInfo: [NSLocalizedDescriptionKey: "timeout"]) }
    return failure
}

var c = connect()
let t0 = Date()
var err = call(c) { p, s in p.hello { pid in print("hello: app pid \(pid)"); s.signal() } }
if let e = err, let launchPath {
    print("first call failed (\(e.localizedDescription)); launching \(launchPath)")
    let sem = DispatchSemaphore(value: 0)
    let cfg = NSWorkspace.OpenConfiguration()
    cfg.activates = false
    NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: launchPath), configuration: cfg) { app, e in
        print("launched pid=\(app?.processIdentifier ?? -1) error=\(String(describing: e))")
        sem.signal()
    }
    sem.wait()
    for _ in 0..<50 {
        c.invalidate()
        c = connect()
        err = call(c) { p, s in p.hello { pid in print("hello after launch: app pid \(pid)"); s.signal() } }
        if err == nil { break }
        Thread.sleep(forTimeInterval: 0.1)
    }
    print(String(format: "time to first successful call incl. launch: %.0f ms", Date().timeIntervalSince(t0) * 1000))
}
if let err {
    print("FAILED: \(err)")
    exit(1)
}

if mode == "echo" {
    let size = Int(args[3])!
    let n = Int(args[4])!
    let payload = Data((0..<size).map { UInt8(truncatingIfNeeded: $0) })
    var samples: [Double] = []
    let start = Date()
    for _ in 0..<n {
        let t = Date()
        let e = call(c) { p, s in p.echo(payload) { out in precondition(out == payload); s.signal() } }
        if let e { print("FAILED: \(e)"); exit(1) }
        samples.append(Date().timeIntervalSince(t) * 1000)
    }
    let total = Date().timeIntervalSince(start)
    samples.sort()
    print(String(format: "echo %d B x %d: p50 %.3f ms p99 %.3f ms, %.1f MB/s each way",
                 size, n, samples[n / 2], samples[min(n - 1, n * 99 / 100)], Double(size * n) / total / 1e6))
}
