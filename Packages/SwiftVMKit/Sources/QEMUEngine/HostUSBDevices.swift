import Foundation
import IOKit
import SwiftVMProtocol
import VMCore

/// Where a USB device of this Mac is, and what it is, which QEMU finds that one device by.
struct HostUSBAddress: Hashable {
    /// The number of the USB bus, as libusb counts: from 0, and the top byte of the device's location.
    var bus: Int
    /// The device's address, which no other device on the bus has.
    var address: Int
    var vendorID: Int
    var productID: Int
}

extension HostUSBAddress {
    /// Looks a device up by its number in the I/O registry, which no other device gets until this Mac
    /// restarts. `nil` when it is gone, or isn't the make it was. Nothing is asked of the device itself.
    init?(of device: USBDevice) {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(device.id))
        guard entry != 0 else { return nil }
        defer { IOObjectRelease(entry) }
        func number(_ key: String) -> Int? {
            IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int
        }
        guard let location = number("locationID"), let address = number("USB Address"), address > 0,
              number("idVendor") == Int(device.vendorID), number("idProduct") == Int(device.productID)
        else { return nil }
        self.init(bus: location >> 24 & 0xff, address: address, vendorID: Int(device.vendorID), productID: Int(device.productID))
    }
}

/// The USB devices of this Mac that a guest on QEMU has.
@MainActor
final class HostUSBDevices {
    private var attached: [USBDevice.ID: (device: USBDevice, port: Int)] = [:]

    private let find: @MainActor (USBDevice) -> HostUSBAddress?
    /// Has QEMU add a device, given as its machine protocol wants it.
    private let plugIn: @MainActor ([String: QMPValue]) async throws -> Void
    /// Has QEMU remove the device with an ID, and says whether it is gone.
    private let unplug: @MainActor (String) async -> Bool
    /// Has this Mac reset a device that QEMU has let go of.
    private let reset: @MainActor (USBDevice.ID) async -> Void

    init(
        find: @escaping @MainActor (USBDevice) -> HostUSBAddress?,
        plugIn: @escaping @MainActor ([String: QMPValue]) async throws -> Void,
        unplug: @escaping @MainActor (String) async -> Bool,
        reset: @escaping @MainActor (USBDevice.ID) async -> Void
    ) {
        self.find = find
        self.plugIn = plugIn
        self.unplug = unplug
        self.reset = reset
    }

    /// The guest's USB ports that they are in.
    var ports: [Int] { attached.values.map(\.port) }

    func attach(_ device: USBDevice, port: Int) async throws {
        guard let address = find(device) else {
            throw VMError.invalidConfiguration("“\(device.name)” isn't with this app any more. It was pulled out, or given back to this Mac.")
        }
        attached[device.id] = (device, port)
        do {
            try await plugIn(QEMUCommandLine.usbDevice(device.id, at: address, port: port))
        } catch {
            attached[device.id] = nil
            throw VMError.invalidConfiguration("The guest couldn't be handed “\(device.name)”. If it was only just detached or plugged in, try again in a moment. (\(error.localizedDescription))")
        }
    }

    /// Takes a device from the guest. A drive may have been in the middle of a transfer, and then answers
    /// nobody until it is reset.
    func detach(_ id: USBDevice.ID) async throws {
        guard let device = attached[id]?.device else { return }
        try await unplug(device)
        attached[id] = nil
        await reset(id)
    }

    /// QEMU has ended, and with it the guest's hold on its devices.
    func letGo() async {
        let ids = Array(attached.keys)
        attached = [:]
        for id in ids {
            await reset(id)
        }
    }

    /// Runs `save` with every device unplugged: QEMU would save them with the machine, which could then
    /// never resume, as a device isn't there to be found again. So nothing is saved if one doesn't go.
    /// If saving fails, the guest carries on, and gets its devices back. `lost` is told of those it doesn't.
    func unplugged(lost: @MainActor (USBDevice.ID) -> Void, whileSaving save: @MainActor () async throws -> Void) async throws {
        var out: [(device: USBDevice, port: Int)] = []
        do {
            for entry in attached.values {
                try await unplug(entry.device)
                out.append(entry)
            }
            try await save()
        } catch {
            for entry in out {
                attached[entry.device.id] = nil
                do {
                    try await attach(entry.device, port: entry.port)
                } catch {
                    await reset(entry.device.id)
                    lost(entry.device.id)
                }
            }
            throw error
        }
    }

    private func unplug(_ device: USBDevice) async throws {
        guard await unplug(QEMUCommandLine.usbDeviceID(for: device.id)) else {
            throw VMError.invalidConfiguration("QEMU didn't let go of “\(device.name)”. Eject it in the guest and pull it out, or shut the virtual machine down.")
        }
    }
}
