import AppKit
import Bridge
import os
import SerialCore
import ServiceManagement

private let log = Logger(subsystem: "io.burns.WebSerial", category: "app")

/// One process, two ways in (ADR 0010):
/// - launchd starts it on demand as the agent behind the XPC service (Safari needs it). It serves the
///   bridge and shows windows only for the chooser and management.
/// - The user opens it from Finder. LaunchServices starts a second, interactive instance that cannot serve
///   XPC (ADR 0003), so it hands off: it starts the agent and asks it to show the management window, then
///   quits. When the agent is already running, LaunchServices reopens it directly instead.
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
        NSApp.mainMenu = MainMenu.make()
        if LaunchRole.current == .agent {
            agent = Agent()
        } else {
            Handoff.run()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        agent?.showManager()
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
    /// Any local process may post these; the only effect is showing the management window.
    static let showManagerNotification = Notification.Name("io.burns.webserial.showManager")
    static let managerShownNotification = Notification.Name("io.burns.webserial.managerShown")

    static var service: SMAppService { SMAppService.agent(plistName: plistName) }
}

/// The launchd-started instance: owns the bridge, grants, devices and windows.
@MainActor
final class Agent {
    let service: BridgeService
    let grants: GrantStore
    private let listener: BridgeListener
    private let chooserPanels = ChooserPanels()
    private let coordinator: ChooserCoordinator
    private let manager: ManagerWindowController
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
        if let problem = grants.loadProblem { problems.append(problem) }

        let devices: any DeviceSource
        do {
            devices = try SystemDevices()
        } catch {
            devices = StaticDevices()
            problems.append("Serial devices cannot be listed: \(error).")
            log.error("device monitor failed: \(String(describing: error), privacy: .public)")
        }
        coordinator = ChooserCoordinator(devices: devices, presenter: chooserPanels)
        service = BridgeService(environment: .init(grants: grants, devices: devices, chooser: coordinator))
        listener = BridgeListener(service: service)
        manager = ManagerWindowController(model: ManagerModel(service: service, grants: grants, startupProblems: problems))
        listener.start()

        let service = service
        // Session grants last as long as the Safari session. With Safari and Safari Technology Preview both
        // running, either one quitting ends them (stricter than tracking each separately).
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard let id = app?.bundleIdentifier, id == "com.apple.Safari" || id == "com.apple.SafariTechnologyPreview" else { return }
            log.notice("Safari quit; ending session permissions")
            Task { await service.endSession() }
        })
        observers.append(DistributedNotificationCenter.default().addObserver(
            forName: AgentService.showManagerNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.showManager() }
            DistributedNotificationCenter.default().postNotificationName(
                AgentService.managerShownNotification, object: nil, userInfo: nil, deliverImmediately: true)
        })
    }

    func showManager() {
        manager.show()
    }
}

/// The Finder-launched instance: start the agent, have it show the management window, quit.
@MainActor
enum Handoff {
    static func run() {
        let agent = AgentService.service
        if agent.status == .notRegistered || agent.status == .notFound {
            do {
                try agent.register()
            } catch {
                log.error("launch agent registration failed: \(String(describing: error), privacy: .public)")
            }
        }
        guard agent.status == .enabled else {
            // Nothing can serve Safari; explain and offer the fix, from this instance.
            ManagerWindowController.showServiceUnavailable(status: agent.status)
            return
        }
        Task {
            if await reachAgent() {
                NSApp.terminate(nil)
            } else {
                ManagerWindowController.showServiceUnavailable(status: agent.status)
            }
        }
    }

    /// Starts the agent if needed and asks it to show the manager until it acknowledges (it may still be
    /// launching when the first request goes out).
    private static func reachAgent() async -> Bool {
        do {
            let kickstart = Process()
            kickstart.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            kickstart.arguments = ["kickstart", "gui/\(getuid())/\(AgentService.label)"]
            try kickstart.run()
            kickstart.waitUntilExit()
            if kickstart.terminationStatus != 0 {
                log.error("launchctl kickstart exited \(kickstart.terminationStatus)")
            }
        } catch {
            log.error("launchctl kickstart failed: \(String(describing: error), privacy: .public)")
        }
        let acknowledged = AsyncStream<Void>.makeStream()
        let center = DistributedNotificationCenter.default()
        let observer = center.addObserver(forName: AgentService.managerShownNotification, object: nil, queue: .main) { _ in
            acknowledged.continuation.yield()
        }
        defer { center.removeObserver(observer) }
        let poster = Task { @MainActor in
            for _ in 0..<20 {
                yieldActivationToAgent()
                center.postNotificationName(AgentService.showManagerNotification, object: nil, userInfo: nil, deliverImmediately: true)
                try await Task.sleep(for: .milliseconds(250))
            }
            acknowledged.continuation.finish()
        }
        defer { poster.cancel() }
        for await _ in acknowledged.stream { return true }
        return false
    }

    /// The user opened us, so we may pass activation on: lets the agent bring its window forward under
    /// cooperative activation (macOS 14).
    private static func yieldActivationToAgent() {
        let me = ProcessInfo.processInfo.processIdentifier
        guard let bundleID = Bundle.main.bundleIdentifier,
              let agent = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first(where: { $0.processIdentifier != me })
        else { return }
        NSApp.yieldActivation(to: agent)
    }
}

@MainActor
enum MainMenu {
    /// Accessory apps show no menu bar, but key equivalents still route through the main menu: Edit for
    /// text fields, Close and Quit.
    static func make() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About WebSerial", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit WebSerial", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Delete", action: #selector(NSText.delete(_:)), keyEquivalent: "")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)

        let windowItem = NSMenuItem()
        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = window
        main.addItem(windowItem)
        NSApp.windowsMenu = window
        return main
    }
}
