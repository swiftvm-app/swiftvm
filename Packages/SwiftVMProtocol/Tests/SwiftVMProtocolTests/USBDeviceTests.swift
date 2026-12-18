import Foundation
import SwiftVMProtocol
import Testing

private let stick = USBDevice(id: 4_302_399_248, vendorID: 0x0781, productID: 0x5581, name: "Ultra", manufacturer: "SanDisk", serialNumber: "4C530001")
private let key = USBDevice(id: 4_302_399_301, vendorID: 0x1050, productID: 0x0407, name: "YubiKey OTP+FIDO+CCID")

@Suite struct USBDeviceTests {
    @Test func readsADevicesNumbersFromItsDescriptor() {
        // What a SanDisk stick hands over: 18 bytes, a device descriptor, USB 3.2, the class left to
        // its interfaces, vendor 0781, product 5581.
        let bytes: [UInt8] = [18, 1, 0x20, 0x03, 0, 0, 0, 9, 0x81, 0x07, 0x81, 0x55, 0x00, 0x01, 1, 2, 3, 1]
        let descriptor = USBDeviceDescriptor(Data(bytes))
        #expect(descriptor?.vendorID == 0x0781)
        #expect(descriptor?.productID == 0x5581)
        #expect(descriptor?.deviceClass == 0)

        // More than the 18 bytes is fine; fewer, or another kind of descriptor, is not one.
        #expect(USBDeviceDescriptor(Data(bytes + [9, 2])) == descriptor)
        #expect(USBDeviceDescriptor(Data(bytes.dropLast())) == nil)
        #expect(USBDeviceDescriptor(Data([18, 2] + bytes.dropFirst(2))) == nil)
        #expect(USBDeviceDescriptor(Data()) == nil)
    }

    @Test func aDeviceIsCalledWhatItCallsItself() {
        let padded = USBDevice(id: 1, vendorID: 0x05e3, productID: 0x0751, name: "USB Storage  \0", manufacturer: " Genesys ", serialNumber: "   ")
        #expect(padded.name == "USB Storage")
        #expect(padded.manufacturer == "Genesys")
        #expect(padded.serialNumber == nil)
        #expect(padded.identifier == "05e3:0751")

        // One that says nothing is called by its numbers.
        #expect(USBDevice(id: 2, vendorID: 0x05e3, productID: 0x0751, name: " ").name == "USB Device 05e3:0751")
        #expect(USBDevice(id: 3, vendorID: 0, productID: 0xa).name == "USB Device 0000:000a")
    }

    @Test func findsTheDeviceSomeoneMeans() {
        let twin = USBDevice(id: 7, vendorID: stick.vendorID, productID: stick.productID, name: "Ultra", serialNumber: "4C530002")
        let devices = [stick, key, twin]
        #expect(devices.matching("4302399301") == [key])
        #expect(devices.matching("1050:0407") == [key])
        #expect(devices.matching(" yubikey otp+fido+ccid ") == [key])
        #expect(devices.matching("4c530002") == [twin])
        // Two of a make go by one name and one pair of numbers.
        #expect(devices.matching("0781:5581") == [stick, twin])
        #expect(devices.matching("Ultra") == [stick, twin])
        // The maker's name in front, as on the box.
        #expect(devices.matching("SanDisk Ultra") == [stick])
        #expect(devices.matching("7") == [twin])
        #expect(devices.matching("Cruzer").isEmpty)
        #expect(devices.matching("").isEmpty)
    }

    @Test func aMachineRemembersTheMakeOfADeviceItTakesByItself() throws {
        var configuration = USBConfiguration()
        #expect(!configuration.connectsAutomatically(stick))

        configuration.setConnectsAutomatically(true, for: stick)
        configuration.setConnectsAutomatically(true, for: stick)
        #expect(configuration.autoConnect == [.init(vendorID: 0x0781, productID: 0x5581, name: "Ultra")])
        #expect(configuration.autoConnect.first?.id == "0781:5581")
        // The same stick plugged in again has another number, and so has its twin.
        #expect(configuration.connectsAutomatically(USBDevice(id: 99, vendorID: 0x0781, productID: 0x5581)))
        #expect(!configuration.connectsAutomatically(key))
        #expect(try JSONDecoder().decode(USBConfiguration.self, from: JSONEncoder().encode(configuration)) == configuration)

        configuration.setConnectsAutomatically(false, for: stick)
        #expect(configuration.autoConnect.isEmpty)
    }

    @Test func whichDevicesAMachineTakesIsThisMacsToSay() {
        var original = VMConfiguration(name: "Box", os: GuestOS(family: .linux), cpuCount: 2, memorySize: 4 << 30, disks: [])
        original.usb.setConnectsAutomatically(true, for: stick)

        // A copy takes none by itself: a device can only be with one guest.
        #expect(original.duplicated(name: "Box copy", sshAlias: "box-copy").usb.autoConnect.isEmpty)

        // Going back to a snapshot brings back the hardware of the time, not what was decided since
        // about this Mac's devices.
        var now = original
        now.usb.setConnectsAutomatically(false, for: stick)
        now.usb.setConnectsAutomatically(true, for: key)
        for includesMemory in [false, true] {
            let snapshot = VMSnapshot(name: "Then", includesMemory: includesMemory, configuration: original)
            #expect(now.reverted(to: snapshot).usb.autoConnect.map(\.id) == ["1050:0407"])
        }
    }
}
