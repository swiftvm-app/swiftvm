import Foundation
import SwiftVMProtocol
import Testing
import VMCore
@testable import SwiftVM

@Suite struct MachineSettingsPaneTests {
    private func configuration(_ os: GuestOS, engine: VMEngineKind? = nil, usb: USBConfiguration = .init()) -> VMConfiguration {
        VMConfiguration(
            name: "Test", os: os, engine: engine, cpuCount: 2, memorySize: 4 * HostResources.gibibyte, disks: [], usb: usb
        )
    }

    private let linux = GuestOS(family: .linux, distribution: "ubuntu", productName: "Ubuntu 26.04")

    @Test func startupIsOnlyForLinuxOnTheVirtualizationFramework() {
        #expect(MachineSettingsPane.panes(for: configuration(linux, engine: .virtualization), usb: .available).contains(.startup))
        #expect(!MachineSettingsPane.panes(for: configuration(linux, engine: .qemu), usb: .available).contains(.startup))
        #expect(!MachineSettingsPane.panes(for: configuration(GuestOS(family: .macOS)), usb: .available).contains(.startup))
    }

    @Test func usbIsOfferedOnlyWhereDevicesCanBeGivenOrTakenBack() {
        let rule = USBConfiguration.DeviceRule(vendorID: 1, productID: 2, name: "Key")
        #expect(MachineSettingsPane.panes(for: configuration(linux, engine: .virtualization), usb: .available).contains(.usb))
        #expect(!MachineSettingsPane.panes(for: configuration(linux, engine: .qemu), usb: .available).contains(.usb))
        #expect(!MachineSettingsPane.panes(for: configuration(linux, engine: .virtualization), usb: .notSigned).contains(.usb))
        // A machine that takes devices by itself keeps the pane, so that they can be taken back.
        let withRule = configuration(linux, engine: .virtualization, usb: USBConfiguration(autoConnect: [rule]))
        #expect(MachineSettingsPane.panes(for: withRule, usb: .notSigned).contains(.usb))
    }

    @MainActor
    @Test func windowsOffersAFixed2880By1800DisplayAlongsideItsCurrentSize() {
        var windows = configuration(GuestOS(family: .windows))
        windows.display = DisplayConfiguration(widthInPixels: 2268, heightInPixels: 1418, automaticallyResizes: false)
        let fixed = DisplayResolution(width: 2880, height: 1800)
        let choices = DisplayResolution.choices(for: windows)
        #expect(choices.contains(fixed))
        #expect(choices.contains(DisplayResolution(windows.display)))
        #expect(!DisplayResolution.choices(for: configuration(linux)).contains(fixed))
    }

    @MainActor
    @Test func newFoldersAreReadOnlyFromTheFirstChangeTheGuestSees() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "swiftvm-app-tests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundle = try VMBundle.create(at: directory.appending(path: "Test.swiftvm"), configuration: configuration(linux))
        let machine = try VirtualMachine(bundle: bundle)
        let editor = SharedFoldersEditor(machine: machine)
        let reference = directory.appending(path: "Reference")
        var changes: [[Bool]] = []
        machine.onConfigurationChange = { changes.append($0.configuration.sharedFolders.map(\.readOnly)) }

        editor.share([reference, directory.appending(path: "Samples")], readOnly: true)
        // Selecting Reference again alongside a writable folder must not grant write access to it.
        editor.share([reference, directory.appending(path: "Work")], readOnly: false)

        #expect(changes == [[true, true], [true, true, false]])
        #expect(try bundle.loadConfiguration().sharedFolders.map(\.readOnly) == [true, true, false])
    }

    @Test func aSavedBridgeCanBeRemovedWithoutBridgingPermission() {
        let shared = NetworkInterfaceConfiguration()
        let bridged = NetworkInterfaceConfiguration(bridgedInterfaceIdentifier: "en7")
        #expect(MachineNetworkOptions(for: shared, canBridge: false) == .sharedOnly)
        #expect(MachineNetworkOptions(for: bridged, canBridge: false) == .switchToShared(from: "en7"))
        #expect(MachineNetworkOptions(for: shared, canBridge: true) == .sharedAndBridged)
        #expect(MachineNetworkOptions(for: bridged, canBridge: true) == .sharedAndBridged)
    }
}
