import Foundation
import SwiftVMProtocol
import Virtualization
import VMCore

extension MachineHost {
    func configure(_ machine: VirtualMachine, changes: ControlRequest.ConfigurationChanges) throws {
        var edited = machine.configuration
        let linux = edited.os.family == .linux && edited.engine == .virtualization
        if let count = changes.cpuCount {
            guard (1...HostResources.cpuCount).contains(count) else {
                throw VMError.invalidConfiguration("Choose between 1 and \(HostResources.cpuCount) processors.")
            }
            edited.cpuCount = count
        }
        if let memory = changes.memoryGigabytes {
            let maximum = Int(HostResources.maximumGuestMemorySize / HostResources.gibibyte)
            guard (1...maximum).contains(memory) else {
                throw VMError.invalidConfiguration("Choose between 1 and \(maximum) GB of memory.")
            }
            edited.memorySize = UInt64(memory) * HostResources.gibibyte
        }
        if changes.widthInPixels != nil || changes.heightInPixels != nil {
            guard let width = changes.widthInPixels, let height = changes.heightInPixels,
                  (1...8192).contains(width), (1...8192).contains(height) else {
                throw VMError.invalidConfiguration("Choose a display resolution up to 8192 × 8192 pixels.")
            }
            edited.display.widthInPixels = width
            edited.display.heightInPixels = height
        }
        if let resize = changes.automaticallyResizes { edited.display.automaticallyResizes = resize }
        if let tpm = changes.tpm {
            guard edited.os.family == .windows else { throw VMError.invalidConfiguration("A TPM is for Windows guests.") }
            edited.boot.tpm = tpm
        }
        if changes.secureBoot != nil || changes.rosetta != nil || changes.nestedVirtualization != nil {
            guard linux else { throw VMError.invalidConfiguration("These startup settings need Linux on Apple virtualization.") }
            if let secure = changes.secureBoot { edited.boot.secureBoot = secure }
            if let rosetta = changes.rosetta { edited.boot.rosetta = rosetta }
            if let nested = changes.nestedVirtualization {
                guard !nested || edited.boot.nestedVirtualization || VZGenericPlatformConfiguration.isNestedVirtualizationSupported else {
                    throw VMError.invalidConfiguration("This Mac can't run virtual machines inside a virtual machine.")
                }
                edited.boot.nestedVirtualization = nested
            }
        }
        if let shared = changes.sharesClipboard, linux, shared != edited.clipboard.isShared, machine.state != .stopped {
            throw VMError.invalidConfiguration("Shut down “\(machine.name)” before changing clipboard sharing.")
        }
        // The settings window disables these controls until shutdown, including during suspension.
        guard machine.state == .stopped || edited == machine.configuration else {
            throw VMError.invalidConfiguration("Shut down “\(machine.name)” before changing its hardware.")
        }

        // The toolbar saves sound changes during a run for the next boot.
        if let output = changes.outputEnabled { edited.audio.outputEnabled = output }
        if let input = changes.inputEnabled { edited.audio.inputEnabled = input }
        if let name = changes.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { edited.name = name }
        if let user = changes.sshUser?.trimmingCharacters(in: .whitespacesAndNewlines) {
            guard user.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
                throw VMError.invalidConfiguration("The SSH user name can't contain control characters.")
            }
            edited.ssh.user = user
        }
        if let port = changes.sshPort {
            guard port > 0 else { throw VMError.invalidConfiguration("The SSH port is a number from 1 to 65535.") }
            edited.ssh.port = port
        }
        if let captures = changes.capturesSystemKeys { edited.keyboard.capturesSystemKeys = captures }
        if let shared = changes.sharesClipboard { edited.clipboard.isShared = shared }
        if let allowed = changes.allowsAutomation { edited.automation.isAllowed = allowed }

        // These edits also update host keys, network reservations, the setup disc or a live USB device.
        if let alias = changes.sshAlias?.trimmingCharacters(in: .whitespaces), !alias.isEmpty, alias != edited.ssh.alias {
            edited.ssh.alias = try checkedAlias(alias, for: machine)
        }
        if let identifier = changes.bridgedInterfaceIdentifier {
            try selectNetwork(of: machine, bridgedTo: identifier.isEmpty ? nil : identifier, in: &edited)
        }
        if let address = changes.macAddress { try selectMACAddress(address, for: machine, in: &edited) }
        var automaticDevice: USBDevice?
        if changes.usbDevice != nil || changes.connectsAutomatically != nil {
            guard edited.engine == .virtualization, let device = changes.usbDevice, let enabled = changes.connectsAutomatically else {
                throw VMError.invalidConfiguration("Choose a USB device and whether it connects automatically.")
            }
            if !enabled, edited.usb.autoConnect.contains(where: { $0.id == device }) {
                edited.usb.autoConnect.removeAll { $0.id == device }
            } else {
                guard let id = UInt64(device), let present = usb.devices.first(where: { $0.id == id }) else {
                    throw VMError.invalidConfiguration("No USB device “\(device)”.")
                }
                edited.usb.setConnectsAutomatically(enabled, for: present)
                if enabled { automaticDevice = present }
            }
        }
        let previous = machine.configuration.ssh.alias
        try saveConfiguration(edited, for: machine)
        forgetHostKeys(from: previous, to: edited.ssh.alias)
        if let automaticDevice { usb.attachIfFree(automaticDevice, to: machine) }
    }
}
