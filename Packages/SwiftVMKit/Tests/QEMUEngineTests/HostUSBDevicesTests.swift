import Foundation
import SwiftVMProtocol
import Testing
@testable import QEMUEngine

@MainActor
struct HostUSBDevicesTests {
    /// A QEMU that takes and gives back devices, unless a test has it refuse.
    @MainActor
    private final class FakeQEMU {
        var plugged: [String: [String: QMPValue]] = [:]
        var refusesToPlugIn = false
        var isPulledOut = false
        var stuck: Set<String> = []
        var reset: [USBDevice.ID] = []
        lazy var devices = makeDevices()

        private func makeDevices() -> HostUSBDevices {
            HostUSBDevices(
                find: { [unowned self] in
                    guard !isPulledOut else { return nil }
                    return HostUSBAddress(bus: 0, address: Int($0.id), vendorID: Int($0.vendorID), productID: Int($0.productID))
                },
                plugIn: { [unowned self] device in
                    guard !refusesToPlugIn else { throw QEMUError.refused("no") }
                    plugged[device["id"]?.string ?? ""] = device
                },
                unplug: { [unowned self] id in
                    guard !stuck.contains(id) else { return false }
                    return plugged.removeValue(forKey: id) != nil
                },
                reset: { [unowned self] in reset.append($0) }
            )
        }
    }

    private struct Full: Error {}
    private let stick = USBDevice(id: 7, vendorID: 0x781, productID: 0x55a9, name: "Stick")
    private let key = USBDevice(id: 8, vendorID: 1, productID: 2, name: "Key")

    /// Bus 0 is a bus like the others, and QEMU has to be told of it and of the make: that is what keeps
    /// it from opening another device of this Mac.
    @Test func namesTheOneDeviceByItsPlaceAndItsMake() async throws {
        let qemu = FakeQEMU()
        try await qemu.devices.attach(stick, port: 5)
        #expect(qemu.plugged["usb-host-7"] == [
            "driver": "usb-host", "id": "usb-host-7", "bus": "usb.0", "port": "5",
            "hostbus": 0, "hostaddr": 7, "vendorid": 0x781, "productid": 0x55a9,
        ])
        #expect(qemu.devices.ports == [5])
        try await qemu.devices.detach(stick.id)
        #expect(qemu.plugged.isEmpty)
        #expect(qemu.devices.ports.isEmpty)
        #expect(qemu.reset == [stick.id])
    }

    @Test func aDeviceThatIsGoneIsNotAskedFor() async {
        let devices = HostUSBDevices(find: { _ in nil }, plugIn: { _ in Issue.record("QEMU was asked for it.") }, unplug: { _ in true }, reset: { _ in })
        await #expect(throws: (any Error).self) { try await devices.attach(stick, port: 4) }
        #expect(devices.ports.isEmpty)
    }

    @Test func aMachineIsSavedWithoutItsDevices() async throws {
        let qemu = FakeQEMU()
        try await qemu.devices.attach(stick, port: 4)
        try await qemu.devices.unplugged(lost: { _ in Issue.record("Nothing was lost.") }) {
            #expect(qemu.plugged.isEmpty)
        }
        #expect(qemu.plugged.isEmpty)
        // A drive that was cut off while it was written to is of use to nobody until it is reset.
        await qemu.devices.letGo()
        #expect(qemu.reset == [stick.id])
    }

    /// What is saved with a device can't be resumed.
    @Test func nothingIsSavedWhileADeviceStays() async throws {
        let qemu = FakeQEMU()
        try await qemu.devices.attach(stick, port: 4)
        try await qemu.devices.attach(key, port: 5)
        qemu.stuck = ["usb-host-8"]
        await #expect(throws: (any Error).self) {
            try await qemu.devices.unplugged(lost: { _ in }) { Issue.record("It was saved.") }
        }
        #expect(Set(qemu.plugged.keys) == ["usb-host-7", "usb-host-8"])
        #expect(Set(qemu.devices.ports) == [4, 5])
    }

    @Test func theGuestGetsItsDevicesBackWhenSavingFails() async throws {
        let qemu = FakeQEMU()
        try await qemu.devices.attach(stick, port: 4)
        await #expect(throws: Full.self) {
            try await qemu.devices.unplugged(lost: { _ in Issue.record("Nothing was lost.") }) { throw Full() }
        }
        #expect(qemu.plugged["usb-host-7"]?["port"] == "4")
    }

    /// Its port is free again, and it is reset, as after any other time a guest lets go of it.
    @Test(arguments: [true, false])
    func aDeviceThatCanNotBeGivenBackIsLetGoOf(isPulledOut: Bool) async throws {
        let qemu = FakeQEMU()
        try await qemu.devices.attach(stick, port: 4)
        var lost: [USBDevice.ID] = []
        await #expect(throws: Full.self) {
            try await qemu.devices.unplugged(lost: { lost.append($0) }) {
                qemu.isPulledOut = isPulledOut
                qemu.refusesToPlugIn = !isPulledOut
                throw Full()
            }
        }
        #expect(lost == [stick.id])
        #expect(qemu.reset == [stick.id])
        #expect(qemu.devices.ports.isEmpty)
    }
}
