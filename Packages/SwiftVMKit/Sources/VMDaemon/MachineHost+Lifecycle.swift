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
    /// macOS answers the power button with a dialog on its own screen. Tell clients who asked
    /// so they can show the dialog without taking focus for a command-line request.
    @discardableResult
    public func shutDown(_ machine: VirtualMachine, thenRestart: Bool = false, interactive: Bool = false) async -> ShutdownRequest? {
        let request = thenRestart ? await machine.restart() : await machine.shutDown()
        if request == .powerButton, machine.configuration.asksBeforeShuttingDown {
            machine.shutdownConfirmation = ShutdownConfirmation(interactive: interactive)
        }
        return request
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
