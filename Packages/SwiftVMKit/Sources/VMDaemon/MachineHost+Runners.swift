import Foundation
import SwiftVMProtocol
import VMCore

extension MachineHost {
    /// Deletes a machine that a daemon before this one made for a GitHub job and didn't get to delete.
    /// Only the mark in its configuration counts. Any other machine stays, whatever it is called.
    func removeLeftoverRunnerCopy(_ machine: VirtualMachine) {
        guard machine.configuration.isRunnerCopy else { return }
        do {
            try deleteRunnerCopy(machine)
        } catch {
            machine.lastError = VMErrorInfo(title: "Couldn't delete “\(machine.name)”", message: error.localizedDescription)
        }
    }

    /// Deletes a copy with its files. It never goes to the Trash: it would only fill the disk there.
    func deleteRunnerCopy(_ machine: VirtualMachine) throws {
        guard machine.configuration.isRunnerCopy else {
            throw VMError.invalidConfiguration("“\(machine.name)” wasn't made for a GitHub job.")
        }
        let alias = machine.configuration.ssh.alias
        try library.remove(machine, movingToTrash: false)
        if !alias.isEmpty {
            sshWriter.forgetHostKey(for: alias)
        }
    }
}
