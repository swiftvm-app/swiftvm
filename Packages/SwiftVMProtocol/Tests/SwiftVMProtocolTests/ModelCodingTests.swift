import Foundation
import SwiftVMProtocol
import Testing

/// Other clients share these fixtures, so only the order of object keys and the formatting may differ.
private func checkFixture<Value: Codable & Equatable>(_ name: String, _ value: Value) throws {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
    let fixture = try Data(contentsOf: url)
    let decoder = JSONDecoder()
    let expected = try decoder.decode(JSONValue.self, from: fixture)
    let encoded = try JSONEncoder().encode(value)
    #expect(try decoder.decode(JSONValue.self, from: encoded) == expected)
    #expect(try decoder.decode(Value.self, from: fixture) == value)
}

@Suite struct ModelCodingTests {
    @Test func machineStates() throws {
        let states: [VMState] = [.stopped, .starting, .running, .paused, .suspending, .suspended, .restoring, .stopping]
        try checkFixture("VMState", states)
    }

    @Test func machineActivities() throws {
        let activities: [VMActivity] = [.takingSnapshot, .reverting, .duplicating, .resizingDisk, .convertingDisk, .moving, .savingTemplate]
        try checkFixture("VMActivity", activities)
    }

    @Test func machineMessages() throws {
        try checkFixture("VMErrorInfo", [
            VMErrorInfo(
                id: UUID(uuidString: "7B0C8D56-3A8E-4B43-9C0E-0C5E7B2B8A11")!, title: "Guest tools",
                message: "Run this command in the guest.", copyableText: "sudo systemctl start swiftvm-agent"
            ),
            VMErrorInfo(
                id: UUID(uuidString: "0D501723-ECC6-4BC6-B65F-0D9A49C3F7BC")!, title: "Disk missing",
                message: "Connect the disk and try again."
            ),
        ])
    }

    @Test func displayPixels() throws {
        try checkFixture("DisplayPixels", DisplayPixels(width: 2560, height: 1600, scale: 2))
    }

    @Test func resourceUsage() throws {
        try checkFixture("ResourceUsage", ResourceUsage(cpuPercent: 123.5, memoryBytes: 6 << 30))
    }

    @Test func usbDevices() throws {
        try checkFixture("USBDevice", [
            USBDevice(id: 4_302_399_248, vendorID: 0x0781, productID: 0x5581, name: "Ultra", manufacturer: "SanDisk", serialNumber: "4C530001"),
            USBDevice(id: 7, vendorID: 0x05e3, productID: 0x0751),
        ])
    }

    @Test func unavailableMachines() throws {
        try checkFixture("UnavailableMachine", [
            UnavailableMachine(
                url: URL(fileURLWithPath: "/Volumes/VM Disk/Web.swiftvm", isDirectory: true), name: "Web",
                reason: .diskNotConnected(volumeName: "VM Disk"), sshAlias: "web", ipv4Addresses: ["192.168.230.10"]
            ),
            UnavailableMachine(
                url: URL(fileURLWithPath: "/Machines/Box.swiftvm", isDirectory: true), name: "Box",
                reason: .diskNotConnected(volumeName: nil), sshAlias: nil, ipv4Addresses: []
            ),
            UnavailableMachine(
                url: URL(fileURLWithPath: "/Machines/Build.swiftvm", isDirectory: true), name: "Build",
                reason: .unreadable("Permission denied"), sshAlias: nil, ipv4Addresses: []
            ),
        ])
    }
}
