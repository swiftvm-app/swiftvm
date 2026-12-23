import AppKit
import SwiftVMProtocol

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var quittingFromCLI = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppModel.shared.client.onAppQuit = { [weak self] in
            // The daemon has checked the machines. A sheet or dialog can still prevent
            // termination, in which case the open subscription tells it to refuse quit.
            guard let self, NSApp.modalWindow == nil, !NSApp.windows.contains(where: { $0.attachedSheet != nil }) else { return }
            self.quittingFromCLI = true
            NSApp.terminate(nil)
            self.quittingFromCLI = false
        }
        DockPresence.shared.keepsDockIcon = { !AppModel.shared.seamlessMachineIDs.isEmpty }
        DockPresence.shared.start()
        UpdateService.shared.start()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Machines keep running without a window; the app stays in the menu bar.
        false
    }

    /// The app was opened again while it runs, from the Finder or Spotlight. With a window open that
    /// comes forward. Without one there is nothing to bring forward but the menu bar item, which someone
    /// who opens the app a second time may not have found: they get the app's settings.
    ///
    /// While a machine is in Seamless Mode, its guest's windows are the app's: the Dock icon opens the
    /// guest's Start menu, as the Windows key would.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !sender.isHidden, let machine = AppModel.shared.seamlessMachineForDock {
            AppModel.shared.showStartMenu(of: machine)
            return false
        }
        // A hidden app has its windows too, and gets them back by being shown again.
        guard !sender.isHidden, !DockPresence.shared.hasWindows else { return true }
        AppModel.shared.windows.showAppSettings()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let client = AppModel.shared.client
        if quittingFromCLI { return .terminateNow }
        let active = client.machines.filter(\.state.isActive)
        guard !active.isEmpty else { return .terminateNow }
        guard let decision = chooseAction(for: active) else { return .terminateCancel }
        Task {
            do {
                _ = try await client.connection.send(.init(command: .quitDecision, decision: decision))
                sender.reply(toApplicationShouldTerminate: true)
            } catch {
                sender.reply(toApplicationShouldTerminate: false)
                client.generalError = VMErrorInfo(title: "Couldn't quit \(AppIdentity.current.name)", message: error.localizedDescription)
            }
        }
        return .terminateLater
    }

    private func chooseAction(for active: [MachineSnapshot]) -> ControlRequest.QuitDecision? {
        let alert = NSAlert()
        alert.messageText = active.count == 1
            ? "“\(active[0].name)” is still running."
            : "\(active.count) virtual machines are still running."
        // The copies that run GitHub jobs are deleted either way.
        let canSuspend = active.allSatisfy { $0.canSuspend || $0.configuration.isRunnerCopy }
        let copies = active.count { $0.configuration.isRunnerCopy }
        var text: [String] = []
        if copies > 0 { text.append("Suspending or shutting down ends running GitHub jobs and deletes the copies they run in.") }
        if copies < active.count {
            text.append(canSuspend
                ? "Suspend saves \(copies > 0 ? "the others’" : "their") state so they pick up where they left off."
                : "At least one virtual machine can't be suspended.")
            text.append("Shut Down turns them off without saving state. A virtual machine without guest tools stops at once.")
        }
        alert.informativeText = text.joined(separator: " ")
        if active.contains(where: { !$0.usbDevices.isEmpty }) {
            alert.informativeText += " Suspending or shutting down returns their USB devices to this Mac."
        }
        let client = AppModel.shared.client
        if client.creations.contains(where: { $0.errorMessage == nil })
            || client.machines.contains(where: { [.moving, .convertingDisk, .savingTemplate].contains($0.activity) }) {
            alert.informativeText += " Suspending or shutting down also cancels creations, moves, disk conversions and template saves in progress."
        }
        alert.informativeText += " Leave Running keeps the machines in the background after you quit."
        alert.addButton(withTitle: "Suspend and Quit").isEnabled = canSuspend
        alert.addButton(withTitle: "Leave Running")
        alert.addButton(withTitle: "Shut Down and Quit")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1B}"

        switch alert.runModal() {
        case .alertFirstButtonReturn: return .suspend
        case .alertSecondButtonReturn: return .leaveRunning
        case .alertThirdButtonReturn: return .shutDown
        default: return nil
        }
    }

    /// Opening a `.swiftvm` bundle from Finder adds it to the library, and shows its window: the panel in
    /// the menu bar, where it is listed from now on, isn't open to show that anything happened.
    func application(_ application: NSApplication, open urls: [URL]) {
        let model = AppModel.shared
        Task {
            for url in urls where url.isFileURL && url.pathExtension == "swiftvm" {
                if let id = await model.client.addMachine(at: url) {
                    model.windows.whenReady { model.windows.showMachine(id) }
                }
            }
        }
    }
}
