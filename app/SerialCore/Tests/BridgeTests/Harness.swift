import Darwin
import Foundation
import SerialCore
import TestSupport
import Testing
@testable import Bridge

// Shared by the Bridge suites: a service with in-memory grants and a hand-set device list, driven through
// the same JSON requests the appex relays, with the user played at the popup chooser.

let originA = "https://a.example"
let originB = "https://b.example"

func usbDevice(
    _ path: String, registryID: UInt64, vendor: UInt16 = 0x10C4, product: UInt16 = 0xEA60, serial: String? = "0001"
) -> SerialDevice {
    SerialDevice(path: path, registryID: registryID, usb: USBDeviceInfo(
        vendorID: vendor, productID: product, serialNumber: serial, manufacturer: "Silicon Labs",
        product: "CP2102 USB to UART Bridge Controller", interfaceNumber: 0, locationID: 0x0110_0000))
}

func hexID(_ c: Character) -> String { String(repeating: c, count: 32) }

/// How the test plays the user at the popup chooser. Every action goes through the same `ui.chooser.*` messages
/// the extension sends, so the native checks behind them are exercised.
enum User {
    /// Picks the first device offered.
    case picks(GrantLifetime)
    /// Closes the chooser (Escape, click-away, popup closed).
    case dismisses
    /// Never opens the popup.
    case ignores
}

struct OpenedChooser {
    let session: String
    let origin: String
    let insecure: Bool
    let devices: [[String: String]]
    var deviceIDs: [String] { devices.compactMap { $0["device"] } }
}

struct Harness {
    let service: BridgeService
    let grants: GrantStore
    let devices: StaticDevices
    let user: User

    init(
        user: User = .ignores, devices: [SerialDevice] = [], limits: BridgeService.Limits = Harness.limits(),
        grants: GrantStore = GrantStore(file: nil), sites: SiteKeys = .perHost,
        activityChanged: (@Sendable (BridgeActivity) -> Void)? = nil
    ) {
        self.grants = grants
        self.devices = StaticDevices(devices)
        self.user = user
        var environment = BridgeService.Environment(grants: grants, devices: self.devices, sites: sites)
        environment.activityChanged = activityChanged
        service = BridgeService(limits: limits, environment: environment)
    }

    static func limits() -> BridgeService.Limits {
        var l = BridgeService.Limits()
        l.maxWaitMs = 2000
        l.chooserInputGuard = .zero
        return l
    }

    func send(
        _ type: String, origin: String? = originA, id: Int = 1, client: ClientID = .local, _ body: [String: Any]
    ) async -> Decoded {
        await call(service, request(type, id: id, origin: origin, body), client: client)
    }

    /// A popup request: never carries an envelope origin.
    func ui(_ type: String, _ body: [String: Any] = [:]) async -> Decoded {
        await send(type, origin: nil, body)
    }

    /// Sends requestPort and lets `user` answer the chooser it opens.
    func requestPort(origin: String = originA, request id: String = hexID("1"), filters: [[String: Any]] = [], waitMs: Int = 1000) async -> Decoded {
        let message = request("serial.requestPort", origin: origin, ["request": id, "filters": filters, "waitMs": waitMs])
        async let reply = call(service, message)
        switch user {
        case .ignores:
            break
        case .dismisses:
            if let chooser = await openChooser(origin) { _ = await ui("ui.chooser.cancel", ["session": chooser.session]) }
        case let .picks(lifetime):
            if let chooser = await openChooser(origin), let device = chooser.deviceIDs.first {
                _ = await select(chooser, device, remember: lifetime == .persistent)
            }
        }
        return await reply
    }

    /// Opens the popup chooser for `origin`, waiting briefly for its request to arrive.
    func openChooser(_ origin: String = originA) async -> OpenedChooser? {
        for _ in 0..<50 {
            if let body = (await ui("ui.chooser.open", ["origin": origin])).body {
                return OpenedChooser(
                    session: body["session"] as! String, origin: body["origin"] as! String, insecure: body["insecure"] as! Bool,
                    devices: body["devices"] as! [[String: String]])
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    func select(_ chooser: OpenedChooser, _ device: String, remember: Bool = false) async -> Decoded {
        await ui("ui.chooser.select", ["session": chooser.session, "device": device, "remember": remember])
    }

    func ports(origin: String = originA) async -> [[String: Any]] {
        (await send("serial.getPorts", origin: origin, [:])).body?["ports"] as? [[String: Any]] ?? []
    }

    func open(
        _ port: String, stream: String = hexID("e"), origin: String = originA, baudRate: Int = 115_200,
        client: ClientID = .local
    ) async -> Decoded {
        await send("port.open", origin: origin, client: client, [
            "port": port, "stream": stream, "baudRate": baudRate, "dataBits": 8, "stopBits": 1, "parity": "none",
            "flowControl": "none",
        ])
    }

    func read(stream: String = hexID("e"), origin: String = originA, offset: Int = 0, waitMs: Int = 0) async -> Decoded {
        await send("stream.read", origin: origin, ["stream": stream, "offset": offset, "maxBytes": 4096, "waitMs": waitMs])
    }
}

func granted(_ reply: Decoded) -> String? {
    reply.body?["status"] as? String == "granted" ? reply.body?["port"] as? String : nil
}

/// Opens the far end of a PTY pair as a plain port, to talk to what the bridge opened.
func peer(_ path: String) async throws -> SerialPort {
    try await SerialPort.open(path: path, options: SerialOptions(baudRate: 115_200))
}

