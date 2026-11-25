import AppKit
import Bridge
import CryptoKit
import os
import SafariServices
import SerialCore
import ServiceManagement

private let log = Logger(subsystem: "io.burns.WebSerial", category: "app")

/// One faceless process, two ways in (ADR 0010, ADR 0011):
/// - launchd starts it on demand as the agent behind the XPC service (Safari needs it). It serves the bridge
///   and shows nothing: the chooser and the management UI are the extension's toolbar popup.
/// - The user opens it from Finder. LaunchServices starts an interactive instance that cannot serve XPC
///   (ADR 0003): it registers the agent if needed, says where the controls are, and quits. When the agent is
///   already running, LaunchServices reopens the agent instead, which says the same.
@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var agent: Agent?

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if LaunchRole.current == .agent {
            agent = Agent()
        } else {
            AgentService.registerIfNeeded()
            Task {
                await Pointer.show()
                NSApp.terminate(nil)
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        Task {
            if let agent {
                await agent.idle.holding { await Pointer.show() }
            } else {
                await Pointer.show()
            }
        }
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

enum LaunchRole {
    case agent
    case interactive

    /// launchd names its jobs' processes by label in XPC_SERVICE_NAME; LaunchServices uses
    /// "application.<bundle id>.…".
    static var current: LaunchRole {
        ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == AgentService.label ? .agent : .interactive
    }
}

enum AgentService {
    static let label = "io.burns.webserial.agent"
    static let plistName = "io.burns.webserial.agent.plist"
    static let extensionIdentifier = "io.burns.WebSerialExtension"

    static var service: SMAppService { SMAppService.agent(plistName: plistName) }

    /// Digest of the launchd plist last registered; launchd keeps the plist it was given at registration.
    private static let registeredPlistKey = "WSRegisteredAgentPlistSHA256"

    /// Bundle the agent was last registered from. launchd keeps launching the agent from the bundle that
    /// registered it, even after that copy is replaced by one elsewhere (a build folder, then /Applications).
    private static let registeredBundlePathKey = "WSRegisteredAgentBundlePath"

    /// Registers the agent, or re-registers it when the bundled plist changed since it was registered (launchd
    /// keeps using the old job definition until then, SMAppService.h) or when this copy of the app is not the
    /// one that registered it. A user who turned the agent off (requiresApproval) is left alone.
    static func registerIfNeeded() {
        let agent = service
        let digest = bundledPlistDigest()
        let bundlePath = Bundle.main.bundleURL.standardizedFileURL.path
        switch agent.status {
        case .notRegistered, .notFound:
            break
        case .enabled where digest != nil && (UserDefaults.standard.string(forKey: registeredPlistKey) != digest
            || UserDefaults.standard.string(forKey: registeredBundlePathKey) != bundlePath):
            log.notice("launch agent plist or app location changed; re-registering from \(bundlePath, privacy: .public)")
            do {
                try agent.unregister()
            } catch {
                log.error("launch agent unregistration failed: \(String(describing: error), privacy: .public)")
                return
            }
        default:
            return
        }
        do {
            try agent.register()
            UserDefaults.standard.set(digest, forKey: registeredPlistKey)
            UserDefaults.standard.set(bundlePath, forKey: registeredBundlePathKey)
        } catch {
            log.error("launch agent registration failed: \(String(describing: error), privacy: .public)")
        }
    }

    private static func bundledPlistDigest() -> String? {
        let url = Bundle.main.bundleURL.appending(path: "Contents/Library/LaunchAgents/\(plistName)")
        do {
            return SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
        } catch {
            log.error("launch agent plist unreadable: \(String(describing: error), privacy: .public)")
            return nil
        }
    }
}

/// The launchd-started instance: owns the bridge, grants and devices. No windows.
@MainActor
final class Agent {
    let service: BridgeService
    let grants: GrantStore
    let idle = IdleController()
    private let listener: BridgeListener
    private var observers: [NSObjectProtocol] = []

    init() {
        var problems: [String] = []
        let file: URL?
        do {
            file = try GrantStore.defaultFile(appGroup: BridgeXPCConfig.appGroup())
        } catch {
            file = nil
            problems.append("Remembered permissions cannot be saved: \(error). Permissions last until WebSerial quits.")
        }
        grants = GrantStore(file: file)

        let devices: any DeviceSource
        do {
            devices = try SystemDevices()
        } catch {
            devices = StaticDevices()
            problems.append("Serial devices cannot be listed: \(error).")
            log.error("device monitor failed: \(String(describing: error), privacy: .public)")
        }
        var environment = BridgeService.Environment(
            grants: grants, devices: devices, problems: problems, sites: Self.siteKeys())
        environment.activityChanged = { [idle] in idle.activityChanged($0) }
        #if WEBSERIAL_DEV
        let pending = DevChooserHook.Pending()
        environment.chooserRequested = { origin in pending.answer(origin) }
        #endif
        service = BridgeService(environment: environment)
        #if WEBSERIAL_DEV
        pending.service = service
        #endif
        listener = BridgeListener(service: service)
        listener.clientsChanged = { [idle] in idle.clientsChanged() }
        idle.start(service: service, listener: listener)
        listener.start()

        let service = service
        // Session grants last as long as the Safari session. With Safari and Safari Technology Preview both
        // running, either one quitting ends them (stricter than tracking each separately). Its pages are gone
        // too, quit or crashed: the streams its appex process used close now instead of at the idle sweep.
        // The appex may outlive the browser by a moment, so this looks again shortly after (ADR 0013).
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard let id = app?.bundleIdentifier, id == "com.apple.Safari" || id == "com.apple.SafariTechnologyPreview" else { return }
            log.notice("\(id, privacy: .public) quit; ending session permissions and closing its streams")
            Task {
                await service.endSession()
                for delay in [0, 1, 3] as [Double] {
                    try? await Task.sleep(for: .seconds(delay))
                    await service.closeStreams(ofClientsWhere: { !Agent.isRunning($0.pid) })
                }
            }
        })
    }
}

extension Agent {
    nonisolated static func isRunning(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    /// Per-site quotas group origins by the Public Suffix List bundled from third_party/psl (ADR 0013).
    static func siteKeys() -> SiteKeys {
        guard let url = Bundle.main.url(forResource: "public_suffix_rules", withExtension: "txt"),
              let rules = try? String(contentsOf: url, encoding: .ascii)
        else {
            log.error("public suffix rules missing; quotas fall back to one group per host")
            return .perHost
        }
        let list = PublicSuffixList(rules: rules)
        return list.isEmpty ? .perHost : SiteKeys(list)
    }
}

/// What opening the app from Finder shows: one alert pointing at the toolbar button (or at the setting that
/// keeps the agent from running), with a shortcut to the right settings pane.
@MainActor
enum Pointer {
    static func show() async {
        let status = AgentService.service.status
        let alert = NSAlert()
        alert.messageText = "WebSerial for Safari"
        alert.addButton(withTitle: "OK")
        switch status {
        case .enabled:
            alert.informativeText = "WebSerial has no window. Choose serial ports and manage which sites can use them from the WebSerial button in Safari’s toolbar."
            alert.addButton(withTitle: "Open Safari Extensions Settings")
        case .requiresApproval:
            alert.alertStyle = .warning
            alert.informativeText = "WebSerial is turned off in Login Items & Extensions, so Safari can’t reach serial devices. Turn on “WebSerial for Safari” to use it."
            alert.addButton(withTitle: "Open Login Items Settings")
        default:
            alert.alertStyle = .warning
            alert.informativeText = "WebSerial’s background service could not be registered, so Safari can’t reach serial devices."
        }
        NSApp.activate()
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        if status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
            return
        }
        do {
            try await SFSafariApplication.showPreferencesForExtension(withIdentifier: AgentService.extensionIdentifier)
        } catch {
            log.error("could not open Safari's extension settings: \(String(describing: error), privacy: .public)")
        }
    }
}
