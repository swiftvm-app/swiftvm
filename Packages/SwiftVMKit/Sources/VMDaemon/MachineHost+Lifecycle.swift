import AgentControl
import Foundation
import SwiftVMProtocol
import VMCore

extension MachineHost {
    public func openMachine(at url: URL) -> VirtualMachine? {
        do {
            return try library.add(VMBundle(url: url))
        } catch {
            generalError = VMErrorInfo(title: "Couldn't open “\(url.lastPathComponent)”", message: error.localizedDescription)
            return nil
        }
    }

    /// Asks the guest to shut down, or to restart once it has.
    ///
    /// A guest with the guest tools just does it. macOS without them answers with a dialog on its own
    /// screen, so the machine's window is brought up for someone to see it. Without an answer the machine
    /// simply stays running.
    ///
    /// - Parameter activatingApp: Also bring the app forward for that dialog, for a request that was
    ///   made by someone at this Mac rather than by the command-line tool.
    @discardableResult
    public func shutDown(_ machine: VirtualMachine, thenRestart: Bool = false, activatingApp: Bool = false) async -> ShutdownRequest? {
        let request = thenRestart ? await machine.restart() : await machine.shutDown()
        if request == .powerButton, machine.configuration.asksBeforeShuttingDown {
            _ = showMachine?(machine, activatingApp)
        }
        return request
    }

    public func delete(_ machine: VirtualMachine) {
        do {
            try remove(machine)
        } catch {
            generalError = VMErrorInfo(title: "Couldn't delete “\(machine.name)”", message: error.localizedDescription)
        }
    }

    /// Deletes each of `machines`. One that can't be deleted, as one that was started in the meantime,
    /// doesn't keep the others from it; what went wrong is said once for all of them.
    public func delete(_ machines: [VirtualMachine]) {
        var problems: [String] = []
        for machine in machines {
            do {
                try remove(machine)
            } catch {
                problems.append("“\(machine.name)”: \(error.localizedDescription)")
            }
        }
        guard !problems.isEmpty else { return }
        generalError = VMErrorInfo(
            title: problems.count == 1 ? "Couldn't delete a virtual machine" : "Couldn't delete \(problems.count) virtual machines",
            message: problems.joined(separator: "\n")
        )
    }

    /// Takes the machine out of the library and its files to the Trash or away for good, as set in Settings.
    func remove(_ machine: VirtualMachine) throws {
        let alias = machine.configuration.ssh.alias
        try library.remove(machine, movingToTrash: !settings.deletesMachinesPermanently)
        if !alias.isEmpty {
            sshWriter.forgetHostKey(for: alias)
        }
    }

    public var activeMachines: [VirtualMachine] {
        library.machines.filter(\.state.isActive)
    }

    /// What remembers a machine's desktop from one call to the next.
    ///
    /// Only for as long as the guest runs: what it had on its screen means nothing after it has started
    /// anew. Nothing is remembered of machines that aren't there any more.
    public func controller(of machine: VirtualMachine) -> MachineController {
        if let known = machineControllers[machine.id], known.run == machine.startCount { return known.controller }
        machineControllers = machineControllers.filter { library.machine(id: $0.key) != nil }
        let controller = MachineController(machine: machine)
        machineControllers[machine.id] = (machine.startCount, controller)
        return controller
    }
}
