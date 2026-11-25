import AppKit
import Bridge
import os
import SerialCore
import SwiftUI

/// Shows each chooser in its own floating panel. The panel is non-activating: under cooperative
/// activation (macOS 14) a background agent may not take focus from Safari, but a non-activating panel can
/// still become key and take keyboard input, the way system permission prompts do.
@MainActor
final class ChooserPanels: NSObject, ChooserPresenter, NSWindowDelegate {
    private var panels: [UUID: (panel: NSPanel, session: ChooserSession)] = [:]

    func present(_ session: ChooserSession) {
        let panel = NSPanel(
            contentRect: .zero, styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.title = "WebSerial"
        panel.contentViewController = NSHostingController(rootView: ChooserView(session: session))
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.delegate = self
        panel.center()
        panels[session.id] = (panel, session)
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        #if WEBSERIAL_DEV
        DevChooserHook.apply(to: session)
        #endif
    }

    func dismiss(_ session: ChooserSession) {
        guard let entry = panels.removeValue(forKey: session.id) else { return }
        entry.panel.delegate = nil
        entry.panel.close()
    }

    /// The close button (or Cmd-W) means Cancel.
    func windowWillClose(_ notification: Notification) {
        guard let panel = notification.object as? NSPanel,
              let entry = panels.first(where: { $0.value.panel === panel })
        else { return }
        entry.value.session.cancel()
    }
}

struct ChooserView: View {
    @Bindable var session: ChooserSession
    @State private var armed = false

    private var isInsecure: Bool { session.request.origin.hasPrefix("http://") && !Origin.isPotentiallyTrustworthy(session.request.origin) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "cable.connector")
                    .font(.system(size: 30))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("“\(session.host)” wants to connect to a serial port")
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(session.request.origin)
                        .font(.callout.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .accessibilityLabel("Requested by \(session.request.origin)")
                    if isInsecure {
                        Label("This site does not use a secure connection.", systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.orange)
                    }
                }
            }

            List(selection: $session.selection) {
                ForEach(session.devices, id: \.registryID) { device in
                    DeviceRow(device: device).tag(device.registryID)
                }
            }
            .listStyle(.bordered)
            .alternatingRowBackgrounds(.disabled)
            .frame(minHeight: 150)
            .overlay {
                if session.devices.isEmpty {
                    ContentUnavailableView {
                        Label("No Compatible Devices", systemImage: "cable.connector.slash")
                    } description: {
                        Text("Connect a serial device to continue.")
                    }
                }
            }
            .contextMenu(forSelectionType: UInt64.self) { _ in
            } primaryAction: { _ in
                session.connect()
            }
            .accessibilityLabel("Serial ports")

            Toggle("Remember this device for \(session.host)", isOn: $session.remember)
                .help("Otherwise the site can use this device until Safari quits.")

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { session.cancel() }
                    .keyboardShortcut(.cancelAction)
                Button("Connect") { session.connect() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!armed || session.selectedDevice == nil)
            }
        }
        .padding(20)
        .frame(width: 480)
        .task {
            // Mirrors the session's own input guard so the button looks the way it behaves.
            try? await Task.sleep(for: session.inputGuard)
            armed = true
        }
    }
}

private struct DeviceRow: View {
    let device: SerialDevice

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(device.displayName)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .help(device.path)
    }

    private var detail: String {
        var parts: [String] = []
        if let usb = device.usb {
            if let maker = usb.manufacturer, !maker.isEmpty { parts.append(maker) }
            parts.append(String(format: "%04X:%04X", usb.vendorID, usb.productID))
        }
        parts.append((device.path as NSString).lastPathComponent)
        return parts.joined(separator: " · ")
    }
}

#if WEBSERIAL_DEV
/// DEV BUILDS ONLY (WEBSERIAL_DEV=1; compiled out of release builds). Lets end-to-end tests answer the
/// chooser unattended: `defaults write io.burns.WebSerial WSDevChooserAutoSelect <path|first|cancel>`
/// (optionally `WSDevChooserRemember -bool true`). The chooser still appears; the hook acts like a user
/// after the input guard. `defaults delete io.burns.WebSerial WSDevChooserAutoSelect` turns it off.
@MainActor
enum DevChooserHook {
    private static let log = Logger(subsystem: "io.burns.WebSerial", category: "dev")

    static func apply(to session: ChooserSession) {
        let defaults = UserDefaults.standard
        guard let choice = defaults.string(forKey: "WSDevChooserAutoSelect") else { return }
        let remember = defaults.bool(forKey: "WSDevChooserRemember")
        log.fault("DEV BUILD: auto-answering chooser with \(choice, privacy: .public)")
        Task { @MainActor in
            try? await Task.sleep(for: session.inputGuard + .milliseconds(300))
            let device = choice == "first" ? session.devices.first : session.devices.first { $0.path == choice }
            guard choice != "cancel", let device else {
                session.cancel()
                return
            }
            session.selection = device.registryID
            session.remember = remember
            session.connect()
        }
    }
}
#endif
