// Test client for scripts/xpc-peer-test.sh: sends one bridge `hello` over the app's XPC service and reports
// whether the listener answered. Signed several ways by the script to stand in for the appex or a foreign
// process. Exit 0: got a reply; 2: the connection was refused or invalidated; 3: timed out.
import Foundation

let args = CommandLine.arguments
guard args.count == 2 else {
    FileHandle.standardError.write(Data("usage: xpc-peer-client <mach-service>\n".utf8))
    exit(64)
}

let connection = NSXPCConnection(machServiceName: args[1], options: [])
connection.remoteObjectInterface = NSXPCInterface(with: BridgeXPC.self)
connection.resume()

let done = DispatchSemaphore(value: 0)
nonisolated(unsafe) var status: Int32 = 3
// @Sendable: libxpc calls this off the main queue; top-level closures are otherwise main-actor-isolated.
let proxy = connection.remoteObjectProxyWithErrorHandler { @Sendable error in
    print("refused: \((error as NSError).domain) \((error as NSError).code)")
    status = 2
    done.signal()
}
guard let bridge = proxy as? BridgeXPC else { exit(70) }
let hello = #"{"v":2,"id":1,"type":"hello","body":{"maxChunkBytes":1024}}"#
bridge.handle(Data(hello.utf8)) { reply in
    print("reply: \(String(decoding: reply, as: UTF8.self))")
    status = 0
    done.signal()
}
_ = done.wait(timeout: .now() + 10)
exit(status)
