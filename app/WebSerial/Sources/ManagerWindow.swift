import AppKit
import Bridge
import ServiceManagement
import SwiftUI

/// Management state for the window: grants, insecure-origin exceptions and which ports are in use. Every
/// change goes through the BridgeService, which closes live connections before reporting back.
@MainActor @Observable
final class ManagerModel {
    private(set) var grants: [Grant] = []
    private(set) var exceptions: [InsecureException] = []
    private(set) var connected: Set<PortID> = []
    private(set) var serviceStatus: SMAppService.Status = AgentService.service.status
    private(set) var saveProblem: String?
    let startupProblems: [String]
    var errorMessage: String?

    @ObservationIgnored private let service: BridgeService
    @ObservationIgnored private let store: GrantStore

    init(service: BridgeService, grants store: GrantStore, startupProblems: [String]) {
        self.service = service
        self.store = store
        self.startupProblems = startupProblems
        refresh()
        _ = store.addObserver { [weak self] in
            Task { @MainActor in self?.refresh() }
        }
        Task { [weak self] in
            await service.setConnectionsObserver { ports in
                Task { @MainActor in self?.connected = ports }
            }
        }
    }

    var origins: [String] { Array(Set(grants.map(\.origin))).sorted() }

    func grants(for origin: String) -> [Grant] { grants.filter { $0.origin == origin } }

    func refresh() {
        grants = store.allGrants
        exceptions = store.insecureExceptions
        saveProblem = store.saveProblem
        serviceStatus = AgentService.service.status
    }

    func revoke(_ ids: Set<PortID>) {
        perform("Couldn’t revoke access") { service in
            for id in ids { try await service.revoke(id) }
        }
    }

    func revokeAll(origin: String) {
        perform("Couldn’t revoke access") { try await $0.revokeAll(origin: origin) }
    }

    func addException(_ origin: String) {
        do {
            try store.addInsecureException(origin)
        } catch {
            errorMessage = "Couldn’t allow \(origin): \(error)"
        }
    }

    func removeExceptions(_ origins: Set<String>) {
        perform("Couldn’t remove the exception") { service in
            for origin in origins { try await service.removeInsecureException(origin) }
        }
    }

    private func perform(_ failure: String, _ action: @escaping @Sendable (BridgeService) async throws -> Void) {
        let service = service
        Task {
            do {
                try await action(service)
            } catch {
                errorMessage = "\(failure): \(error)"
            }
            refresh()
        }
    }
}

@MainActor
final class ManagerWindowController {
    private let model: ManagerModel
    private var window: NSWindow?
    /// The interactive instance's explanation window when the agent cannot run.
    private static var unavailableWindow: NSWindow?

    init(model: ManagerModel) {
        self.model = model
    }

    func show() {
        let window = window ?? makeWindow(title: "WebSerial", root: ManagerView(model: model), autosave: "WebSerialManager")
        self.window = window
        model.refresh()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    static func showServiceUnavailable(status: SMAppService.Status) {
        let window = unavailableWindow ?? makeWindow(
            title: "WebSerial", root: ServiceUnavailableView(status: status), autosave: nil)
        unavailableWindow = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
}

@MainActor
private func makeWindow(title: String, root: some View, autosave: String?) -> NSWindow {
    let window = NSWindow(contentViewController: NSHostingController(rootView: root))
    window.title = title
    window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
    window.isReleasedWhenClosed = false
    window.center()
    if let autosave { window.setFrameAutosaveName(autosave) }
    return window
}

// MARK: Views

struct ManagerView: View {
    @Bindable var model: ManagerModel
    @State private var selection = Set<PortID>()
    @State private var exceptionSelection = Set<String>()
    @State private var addingException = false
    @State private var confirmingRevoke: Set<PortID>?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(model.startupProblems + [model.saveProblem].compactMap { $0 }, id: \.self) { problem in
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.serviceStatus != .enabled {
                ServiceStatusNote(status: model.serviceStatus)
            }
            siteAccess
            insecureSites
        }
        .padding(20)
        .frame(minWidth: 520, idealWidth: 560, minHeight: 520, idealHeight: 600)
        .sheet(isPresented: $addingException) {
            AddExceptionSheet { model.addException($0) }
        }
        .confirmationDialog(
            "Revoke access to a device that is in use?", isPresented: Binding(
                get: { confirmingRevoke != nil }, set: { if !$0 { confirmingRevoke = nil } })
        ) {
            Button("Revoke", role: .destructive) {
                if let ids = confirmingRevoke { model.revoke(ids) }
            }
        } message: {
            Text("The site’s connection to the device closes immediately.")
        }
        .alert("WebSerial", isPresented: Binding(
            get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })
        ) {
            Button("OK") {}
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    private var siteAccess: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Site Access").font(.headline)
            Text("Sites can only use devices you chose for them. Revoking access takes effect immediately and closes any open connection.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            List(selection: $selection) {
                ForEach(model.origins, id: \.self) { origin in
                    Section(origin) {
                        ForEach(model.grants(for: origin)) { grant in
                            GrantRow(grant: grant, inUse: model.connected.contains(grant.id)).tag(grant.id)
                        }
                    }
                }
            }
            .listStyle(.bordered)
            .frame(minHeight: 200)
            .overlay {
                if model.grants.isEmpty {
                    Text("No site has access to a serial device.").foregroundStyle(.secondary)
                }
            }
            .onDeleteCommand { requestRevoke(selection) }
            .contextMenu(forSelectionType: PortID.self) { ids in
                Button("Revoke Access") { requestRevoke(ids) }
                let origins = Set(model.grants.filter { ids.contains($0.id) }.map(\.origin))
                if origins.count == 1, let origin = origins.first {
                    Button("Revoke All Access for \(origin)") { requestRevoke(Set(model.grants(for: origin).map(\.id))) }
                    Divider()
                    Button("Copy Origin") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(origin, forType: .string)
                    }
                }
            }
            HStack {
                Button("Revoke Access") { requestRevoke(selection) }
                    .disabled(selection.isEmpty)
                Spacer()
            }
        }
    }

    private var insecureSites: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Insecure Sites").font(.headline)
            Text("Web Serial works only on secure (HTTPS) sites unless you add a plain-HTTP site here, such as a Home Assistant server on your local network.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            List(selection: $exceptionSelection) {
                ForEach(model.exceptions) { exception in
                    Label(exception.origin, systemImage: "exclamationmark.triangle")
                        .tag(exception.origin)
                }
            }
            .listStyle(.bordered)
            .frame(minHeight: 90)
            .onDeleteCommand { removeSelectedExceptions() }
            .contextMenu(forSelectionType: String.self) { origins in
                Button("Remove") { model.removeExceptions(origins) }
            }
            HStack(spacing: 2) {
                Button { addingException = true } label: { Image(systemName: "plus") }
                    .help("Allow an insecure site")
                    .accessibilityLabel("Add insecure site")
                Button { removeSelectedExceptions() } label: { Image(systemName: "minus") }
                    .help("Remove the selected sites")
                    .accessibilityLabel("Remove selected insecure sites")
                    .disabled(exceptionSelection.isEmpty)
                Spacer()
            }
            .buttonStyle(.borderless)
        }
    }

    private func requestRevoke(_ ids: Set<PortID>) {
        guard !ids.isEmpty else { return }
        if ids.contains(where: model.connected.contains) {
            confirmingRevoke = ids
        } else {
            model.revoke(ids)
        }
        selection.subtract(ids)
    }

    private func removeSelectedExceptions() {
        model.removeExceptions(exceptionSelection)
        exceptionSelection.removeAll()
    }
}

private struct GrantRow: View {
    let grant: Grant
    let inUse: Bool

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(grant.deviceName)
                if let ids = grant.usbIDs {
                    Text(String(format: "USB %04X:%04X", ids.vendorID, ids.productID))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if inUse {
                Label("In Use", systemImage: "circle.fill")
                    .labelStyle(.titleAndIcon)
                    .font(.caption)
                    .foregroundStyle(.green)
            }
            Text(grant.lifetime == .persistent ? "Remembered" : "Until Safari quits")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

private struct AddExceptionSheet: View {
    let add: (String) -> Void
    @State private var text = ""
    @Environment(\.dismiss) private var dismiss

    private var origin: String? { Origin.insecureOrigin(fromUserInput: text) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Allow an Insecure Site?").font(.headline)
            Text("This site does not use HTTPS. Anyone who can tamper with its traffic on your network could use the serial devices you connect to it. Only add sites you trust, on networks you trust.")
                .fixedSize(horizontal: false, vertical: true)
            TextField("Site address", text: $text, prompt: Text("homeassistant.local:8123"))
                .onSubmit(commit)
            Group {
                if let origin {
                    Text("Allows \(origin)")
                } else if !text.isEmpty {
                    Text("Enter a plain-HTTP address. HTTPS and localhost sites don’t need an exception.")
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Allow", action: commit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(origin == nil)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func commit() {
        guard let origin else { return }
        add(origin)
        dismiss()
    }
}

private struct ServiceStatusNote: View {
    let status: SMAppService.Status

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            if status == .requiresApproval {
                Button("Open Login Items Settings…") { SMAppService.openSystemSettingsLoginItems() }
            }
        }
    }

    private var message: String {
        switch status {
        case .requiresApproval:
            "WebSerial is turned off in Login Items & Extensions, so Safari can’t reach serial devices. Turn on “WebSerial for Safari” to use it."
        case .notRegistered, .notFound:
            "WebSerial’s background service could not be registered, so Safari can’t reach serial devices."
        default:
            "WebSerial’s background service isn’t running."
        }
    }
}

private struct ServiceUnavailableView: View {
    let status: SMAppService.Status

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("WebSerial for Safari").font(.title2)
            ServiceStatusNote(status: status)
            HStack {
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}
