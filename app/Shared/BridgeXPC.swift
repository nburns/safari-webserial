// XPC contract between the appex (thin relay) and the main app. Shared by both targets.
import Foundation

@objc(WSBridgeXPC) public protocol BridgeXPC {
    /// One bridge protocol request (JSON, docs/protocol.md) in, one reply out. The app validates everything.
    func handle(_ request: Data, reply: @escaping @Sendable (Data) -> Void)
}

public enum BridgeXPCConfig {
    public static let appGroupKey = "WSAppGroupIdentifier"
    /// The only client the app's listener accepts (ADR 0004).
    public static let appexIdentifier = "io.burns.WebSerialExtension"

    /// The team-prefixed App Group both targets are entitled to.
    public static func appGroup(bundle: Bundle = .main) -> String {
        guard let group = bundle.object(forInfoDictionaryKey: appGroupKey) as? String, !group.isEmpty else {
            fatalError("\(appGroupKey) missing from Info.plist")
        }
        return group
    }

    /// Mach service names reachable from the sandboxed appex must be prefixed with its app group (ADR 0003).
    public static func machServiceName(bundle: Bundle = .main) -> String {
        appGroup(bundle: bundle) + ".xpc"
    }
}
