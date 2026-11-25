import Foundation
import IOKit
import IOKit.serial

/// USB descriptor data for a serial device's USB ancestor.
public struct USBDeviceInfo: Sendable, Hashable, Codable {
    public let vendorID: UInt16
    public let productID: UInt16
    /// The iSerialNumber string; nil when the device has none (empty strings count as none).
    public let serialNumber: String?
    public let manufacturer: String?
    public let product: String?
    /// bInterfaceNumber of the interface the port belongs to; tells apart the ports of multi-port chips
    /// (e.g. FT2232), which share VID, PID and serial number.
    public let interfaceNumber: Int?
    /// Bus topology position: stable while the device stays in the same physical USB port.
    public let locationID: UInt32?

    public init(
        vendorID: UInt16,
        productID: UInt16,
        serialNumber: String?,
        manufacturer: String?,
        product: String?,
        interfaceNumber: Int?,
        locationID: UInt32?
    ) {
        self.vendorID = vendorID
        self.productID = productID
        self.serialNumber = serialNumber.flatMap { $0.isEmpty ? nil : $0 }
        self.manufacturer = manufacturer
        self.product = product
        self.interfaceNumber = interfaceNumber
        self.locationID = locationID
    }
}

/// How a device is recognized again after it is unplugged and replugged, for grants (ADR 0008). Never sent
/// to pages: Web Serial only exposes vendor and product IDs.
public enum DeviceIdentity: Sendable, Hashable, Codable {
    /// Stable across replug into any USB port. Not unique if a vendor ships one serial number on every
    /// unit (common on cheap adapters); such devices are then indistinguishable, as in Chrome.
    case usbSerialNumber(vendorID: UInt16, productID: UInt16, serialNumber: String, interface: Int?)
    /// No serial number: stable only while the device is replugged into the same physical USB port. Moving
    /// it to another port makes it a new device; swapping two identical devices between ports swaps them.
    case usbLocation(vendorID: UInt16, productID: UInt16, locationID: UInt32, interface: Int?)
    /// Not USB (Bluetooth, built-in, virtual): the callout path, which macOS derives from the device name.
    case path(String)

    public init(path: String, usb: USBDeviceInfo?) {
        guard let usb else {
            self = .path(path)
            return
        }
        if let serial = usb.serialNumber {
            self = .usbSerialNumber(
                vendorID: usb.vendorID, productID: usb.productID, serialNumber: serial, interface: usb.interfaceNumber)
        } else if let location = usb.locationID {
            self = .usbLocation(
                vendorID: usb.vendorID, productID: usb.productID, locationID: location, interface: usb.interfaceNumber)
        } else {
            self = .path(path)
        }
    }
}

/// A serial port as found in the I/O Registry. Native-only: device lists never reach pages.
public struct SerialDevice: Sendable, Hashable, Identifiable {
    /// The callout device (/dev/cu.*), which opens without waiting for carrier detect.
    public let path: String
    /// IORegistry entry ID of the IOSerialBSDClient; unique for this attachment, new after replug.
    public let registryID: UInt64
    public let usb: USBDeviceInfo?

    public var id: DeviceIdentity { DeviceIdentity(path: path, usb: usb) }

    public init(path: String, registryID: UInt64, usb: USBDeviceInfo?) {
        self.path = path
        self.registryID = registryID
        self.usb = usb
    }

    /// Every serial port currently present, sorted by path.
    public static func enumerate() throws(SerialError) -> [SerialDevice] {
        var iterator: io_iterator_t = 0
        let status = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOSerialBSDServiceValue), &iterator)
        guard status == KERN_SUCCESS else {
            throw SerialError(.unknown, "IOServiceGetMatchingServices failed: \(Registry.describe(status))")
        }
        defer { IOObjectRelease(iterator) }
        return Registry.devices(in: iterator).sorted { $0.path < $1.path }
    }
}

/// I/O Registry reads. Kept here so the property keys and the parent walk are in one place.
enum Registry {
    static func describe(_ status: kern_return_t) -> String {
        String(cString: mach_error_string(status)) + " (\(status))"
    }

    static func registryID(_ entry: io_registry_entry_t) -> UInt64? {
        var id: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(entry, &id) == KERN_SUCCESS ? id : nil
    }

    /// Consumes the iterator's entries.
    static func devices(in iterator: io_iterator_t) -> [SerialDevice] {
        var devices: [SerialDevice] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            if let device = device(for: service) { devices.append(device) }
        }
        return devices
    }

    /// Nil for entries without a callout device or registry ID (not usable as a port).
    static func device(for service: io_service_t) -> SerialDevice? {
        guard let path = string(service, kIOCalloutDeviceKey), let id = registryID(service) else { return nil }
        return SerialDevice(path: path, registryID: id, usb: usbInfo(above: service))
    }

    /// Walks up the service plane to the nearest USB interface and device. Matching on class (rather than
    /// searching parents for "idVendor") avoids picking up IDs from an unrelated ancestor such as a
    /// Bluetooth controller.
    static func usbInfo(above service: io_service_t) -> USBDeviceInfo? {
        var interfaceNumber: Int?
        var entry = service
        IOObjectRetain(entry)
        defer { IOObjectRelease(entry) }
        while true {
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS else { return nil }
            IOObjectRelease(entry)
            entry = parent
            if interfaceNumber == nil, conforms(entry, to: ["IOUSBHostInterface", "IOUSBInterface"]) {
                interfaceNumber = number(entry, "bInterfaceNumber").map { Int($0) }
            }
            if conforms(entry, to: ["IOUSBHostDevice", "IOUSBDevice"]) {
                guard let vendor = number(entry, "idVendor"), let product = number(entry, "idProduct"),
                      let vendorID = UInt16(exactly: vendor), let productID = UInt16(exactly: product)
                else { return nil }
                return USBDeviceInfo(
                    vendorID: vendorID,
                    productID: productID,
                    serialNumber: string(entry, "USB Serial Number") ?? string(entry, "kUSBSerialNumberString"),
                    manufacturer: string(entry, "USB Vendor Name") ?? string(entry, "kUSBVendorString"),
                    product: string(entry, "USB Product Name") ?? string(entry, "kUSBProductString"),
                    interfaceNumber: interfaceNumber,
                    locationID: number(entry, "locationID").flatMap { UInt32(exactly: $0) }
                )
            }
        }
    }

    private static func conforms(_ entry: io_registry_entry_t, to classes: [String]) -> Bool {
        classes.contains { IOObjectConformsTo(entry, $0) != 0 }
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private static func string(_ entry: io_registry_entry_t, _ key: String) -> String? {
        property(entry, key) as? String
    }

    private static func number(_ entry: io_registry_entry_t, _ key: String) -> Int64? {
        (property(entry, key) as? NSNumber)?.int64Value
    }
}
