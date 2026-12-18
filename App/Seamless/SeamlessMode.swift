import AppKit
import SwiftVMProtocol

extension AppModel {
    func isSeamless(_ machine: MachineSnapshot) -> Bool {
        seamlessMachineIDs.contains(machine.id)
    }

    /// Whether Seamless Mode is something to offer for a machine at all: a Windows guest on QEMU.
    func offersSeamlessMode(for machine: MachineSnapshot) -> Bool {
        machine.configuration.engine == .qemu && machine.configuration.os.family == .windows
    }

    /// The machine whose Start menu the app's Dock icon opens: the one in Seamless Mode used last.
    var seamlessMachineForDock: MachineSnapshot? {
        seamlessMachineIDs.last.flatMap { client.machine(id: $0) }
    }

    /// Shows the guest's windows one by one on the Mac, instead of its whole screen in the machine's
    /// window, which closes.
    func enterSeamlessMode(_ machine: MachineSnapshot) {
        guard !isSeamless(machine) else { return }
        guard machine.canShowGuestWindows else {
            client.machineErrors[machine.id] = VMErrorInfo(
                title: "“\(machine.name)” can't enter Seamless Mode",
                message: "Seamless Mode needs a running Windows guest with the latest guest tools. Choose Install Guest Tools… to update them."
            )
            return
        }
        let display = DisplayClient(machineID: machine.id, capturesSystemKeys: machine.configuration.keyboard.capturesSystemKeys)
        let session = SeamlessSession(display: SeamlessClient(client: display))
        session.onEnd = { [weak self] problem in
            guard let self else { return }
            exitSeamlessMode(machine.id, reopeningWindow: problem != nil)
            if let problem {
                client.machineErrors[machine.id] = VMErrorInfo(title: "“\(machine.name)” left Seamless Mode", message: problem)
            }
        }
        session.onUse = { [weak self] in self?.markSeamlessUse(of: machine.id) }
        // The machine's window shows the whole screen, and would ask for its own size of it.
        WindowSpaces.window(id: WindowID.machine, machineID: machine.id)?.close()
        seamlessSessions[machine.id] = session
        markSeamlessUse(of: machine.id)
        // The Dock icon is the way to the Start menu.
        DockPresence.shared.windowWillOpen()
        windows.bringAppForward()
        session.start()
    }

    /// Shows the guest's whole screen in the machine's window again.
    func exitSeamlessMode(_ id: UUID, reopeningWindow: Bool = true) {
        guard let session = seamlessSessions.removeValue(forKey: id) else { return }
        seamlessMachineIDs.removeAll { $0 == id }
        updateDockIcon()
        session.stop()
        if reopeningWindow, client.machine(id: id)?.state.isActive == true {
            windows.showMachine(id)
        }
        DockPresence.shared.refresh()
    }

    /// Opens the Start menu of a machine in Seamless Mode.
    func showStartMenu(of machine: MachineSnapshot) {
        guard let session = seamlessSessions[machine.id] else { return }
        markSeamlessUse(of: machine.id)
        windows.bringAppForward()
        session.showStartMenu()
    }

    private func markSeamlessUse(of id: UUID) {
        guard seamlessMachineIDs.last != id else { return }
        seamlessMachineIDs.removeAll { $0 == id }
        seamlessMachineIDs.append(id)
        updateDockIcon()
    }

    /// The Dock icon shows the Windows key while it opens a Start menu, and the app's own icon otherwise.
    private func updateDockIcon() {
        NSApp.applicationIconImage = seamlessMachineIDs.isEmpty ? nil : .startMenu
    }
}
