import Foundation
import SSHIntegration
import SwiftVMProtocol
import VMControl
import VMCore

extension MachineHost {
    /// The machine being created, or that failed to be, that `identifier` names, by its name or the SSH
    /// name it is going to get.
    private func creation(named identifier: String) -> MachineCreation? {
        let lowered = identifier.lowercased()
        return creations.first { $0.name.lowercased() == lowered } ?? creations.first { SSHAlias.slug(from: $0.name) == lowered }
    }

    /// The creation that `identifier` names, where a machine could be named by it too. A name goes before
    /// an SSH name: a machine that was renamed keeps its SSH name, which can be a new machine's name, and
    /// `swiftvm delete` of the new one mustn't delete the old.
    func creationRatherThanMachine(_ identifier: String) -> MachineCreation? {
        let lowered = identifier.lowercased()
        if let id = UUID(uuidString: identifier), library.machine(id: id) != nil { return nil }
        if library.machines.contains(where: { $0.name.lowercased() == lowered }) { return nil }
        if let creation = creations.first(where: { $0.name.lowercased() == lowered }) { return creation }
        if library.machines.contains(where: { $0.configuration.ssh.alias == lowered }) { return nil }
        return creations.first { SSHAlias.slug(from: $0.name) == lowered }
    }

    /// Why a new machine can't have this name, and what frees it when a creation holds it.
    func nameTakenProblem(_ name: String) -> String {
        guard let creation = creation(named: name), creation.name.lowercased() == name.lowercased() else {
            return "A virtual machine named “\(name)” already exists."
        }
        let identifier = shellWord(creation.name)
        guard let error = creation.errorMessage else {
            return "“\(creation.name)” is being created already: \(progress(of: creation)). `swiftvm wait \(identifier)` waits until it is ready, `swiftvm delete \(identifier)` cancels it."
        }
        return "“\(creation.name)” couldn't be created: \(MachineHost.sentence(error)) `swiftvm delete \(identifier)` clears it, so that the name can be used again."
    }

    /// `Downloading… (42%)`
    private func progress(of creation: MachineCreation) -> String {
        creation.status + (creation.fraction.map { " (\(Int(($0 * 100).rounded()))%)" } ?? "")
    }

    /// Finds a machine by UUID, name or SSH alias (case-insensitive).
    func findMachine(_ identifier: String) -> VirtualMachine? {
        if let id = UUID(uuidString: identifier), let machine = library.machine(id: id) {
            return machine
        }
        let lowered = identifier.lowercased()
        return library.machines.first { $0.name.lowercased() == lowered }
            ?? library.machines.first { $0.configuration.ssh.alias == lowered }
    }

    struct SnapshotLookupProblem: Error {
        var message: String
    }

    /// Finds a snapshot by UUID or by name (case-insensitive).
    func findSnapshot(_ identifier: String, of machine: VirtualMachine) -> Result<VMSnapshot, SnapshotLookupProblem> {
        if let id = UUID(uuidString: identifier), let snapshot = machine.snapshots.first(where: { $0.id == id }) {
            return .success(snapshot)
        }
        let matches = machine.snapshots.filter { $0.name.lowercased() == identifier.lowercased() }
        guard let snapshot = matches.first else {
            return .failure(.init(message: "“\(machine.name)” has no snapshot named “\(identifier)”."))
        }
        guard matches.count == 1 else {
            return .failure(.init(message: "More than one snapshot is named “\(identifier)”. Use its ID from `swiftvm snapshots`."))
        }
        return .success(snapshot)
    }

    /// Finds a template by UUID or by name (case-insensitive).
    func findTemplate(_ identifier: String) throws -> VMTemplate {
        if let id = UUID(uuidString: identifier), let template = templates.templates.first(where: { $0.id == id }) {
            return template
        }
        let matches = templates.templates.filter { $0.name.lowercased() == identifier.lowercased() }
        guard let template = matches.first else {
            throw VMError.invalidConfiguration(["No template named “\(identifier)”.", missingTemplatesFolderNote].compactMap { $0 }.joined(separator: " "))
        }
        guard matches.count == 1 else {
            throw VMError.invalidConfiguration("More than one template is named “\(identifier)”. Use its ID from `swiftvm templates`.")
        }
        return template
    }

    /// What to say when the folder that was chosen for templates isn't there, and none of them is listed.
    var missingTemplatesFolderNote: String? {
        guard templates.isDirectoryMissing else { return nil }
        let folder = (templates.directory.path as NSString).abbreviatingWithTildeInPath
        return "The folder for templates, \(folder), isn't there. If it is on an external disk, connect the disk."
    }

    /// Finds the one USB device among `devices` that `text` names: by its number, its `vendor:product`,
    /// its serial number or its name.
    ///
    /// - Parameters:
    ///   - preferringFree: When several fit, take the one no guest has, if that is one.
    ///   - anyOfOneMake: When several of one make fit, any of them will do: what is asked for goes by make.
    func findUSBDevice(
        _ text: String, among devices: [USBDevice], preferringFree: Bool = false, anyOfOneMake: Bool = false
    ) throws -> USBDevice {
        var matches = devices.matching(text)
        if matches.count > 1, preferringFree {
            let free = matches.filter { usb.holder(of: $0.id) == nil }
            if free.count == 1 {
                matches = free
            }
        }
        if anyOfOneMake, Set(matches.map(\.identifier)).count == 1 {
            matches = Array(matches.prefix(1))
        }
        guard let device = matches.first else {
            throw VMError.invalidConfiguration("No USB device “\(text)”. `swiftvm usb` lists the ones this Mac has given \(AppIdentity.current.name).")
        }
        guard matches.count == 1 else {
            throw VMError.invalidConfiguration("More than one USB device fits “\(text)”. Use its number from `swiftvm usb`.")
        }
        return device
    }

    func notFound(_ identifier: String) -> ControlResponse {
        let lowered = identifier.lowercased()
        if let creation = creation(named: identifier) {
            let name = shellWord(creation.name)
            guard let error = creation.errorMessage else {
                return .failure("“\(creation.name)” is still being created: \(progress(of: creation)). `swiftvm wait \(name)` waits until it is ready, `swiftvm delete \(name)` cancels it.")
            }
            return .failure("“\(creation.name)” couldn't be created: \(MachineHost.sentence(error)) `swiftvm delete \(name)` clears it, so that the name can be used again.")
        }
        if let away = library.unavailableMachines.first(where: { $0.name.lowercased() == lowered || $0.sshAlias == lowered }) {
            return .failure(away.explanation)
        }
        return .failure("No virtual machine named “\(identifier)”.")
    }
}

extension UnavailableMachine {
    /// Why it can't be used and what would change that, in a sentence or two.
    public var explanation: String {
        switch reason {
        case .diskNotConnected(let volumeName?):
            "“\(name)” is kept on “\(volumeName)”, which isn't connected. Connect the disk to use it."
        case .diskNotConnected(nil):
            "“\(name)” is kept on a disk that isn't connected. Connect the disk to use it."
        case .unreadable(let reason):
            "“\(name)” can't be opened: \(reason)"
        }
    }
}
