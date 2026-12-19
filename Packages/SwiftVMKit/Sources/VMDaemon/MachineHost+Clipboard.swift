import VMCore

extension MachineHost {
    func observeGuestClipboards() {
        library.onGuestAgentChange = { [weak self] machine in self?.clipboardSharing.update(machine) }
        library.onGuestClipboard = { [weak self] machine, text in self?.clipboardSharing.guest(machine, didCopy: text) }
        library.onGuestClipboardFiles = { [weak self] machine, paths in self?.clipboardSharing.guest(machine, didCopyFiles: paths) }
        library.onGuestClipboardRequest = { [weak self] machine in self?.clipboardSharing.guestWantsClipboard(machine) }
    }

    func syncClipboardSharing() {
        for machine in library.machines {
            clipboardSharing.update(machine)
        }
    }
}
