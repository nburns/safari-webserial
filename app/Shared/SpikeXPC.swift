// M0 SPIKE: throwaway XPC contract shared by the app and the appex. Replaced in M1.
import Foundation

@objc(WSSpikeXPC) public protocol SpikeXPC {
    func echo(_ data: Data, reply: @escaping @Sendable (Data) -> Void)
    func hello(reply: @escaping @Sendable (Int32) -> Void)
}

public enum SpikeConfig {
    public static let appGroupKey = "WSAppGroupIdentifier"

    /// Mach service names reachable from the sandboxed appex must be prefixed with its app group.
    public static func machServiceName(bundle: Bundle = .main) -> String {
        guard let group = bundle.object(forInfoDictionaryKey: appGroupKey) as? String, !group.isEmpty else {
            fatalError("\(appGroupKey) missing from Info.plist")
        }
        return group + ".xpc"
    }
}
