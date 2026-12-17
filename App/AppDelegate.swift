import AppKit
import VMCore
import VMDaemon

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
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

    /// Whether macOS has put the question of quitting to the app since the app last asked to quit.
    private static var wasAskedToTerminate = false

    private static var unattendedQuitTimer: Timer?

    /// Give the command-line tool time to receive its answer.
    static func quitUnattended() {
        unattendedQuitTimer = terminate(after: 0.2)
    }

    private static func cancelUnattendedQuit() {
        AppModel.shared.host.cancelUnattendedQuit()
        unattendedQuitTimer?.invalidate()
        unattendedQuitTimer = nil
    }

    /// Asks the app to quit from the run loop, not from the task that wants it to.
    ///
    /// A quit that is asked for inside a task and answered with "later" never finishes. The answer is
    /// given by another task, and no other task runs on the main actor while the first is still inside
    /// `terminate`, waiting for that answer.
    ///
    /// - Returns: The timer that will ask, for a caller that may want to call it off.
    @discardableResult
    static func terminate(after delay: TimeInterval = 0) -> Timer {
        let timer = Timer(timeInterval: delay, repeats: false) { _ in
            MainActor.assumeIsolated {
                wasAskedToTerminate = false
                NSApp.terminate(nil)
                // Still here, and never asked: macOS called the quit off by itself, as it does while a
                // sheet is open. A quit for the command-line tool is off with it. Left on, the app
                // would turn every command down as "quitting" for as long as it runs.
                if !wasAskedToTerminate {
                    cancelUnattendedQuit()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    /// Quitting with machines running would cut their power, so offer to suspend or shut them down first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Self.wasAskedToTerminate = true
        let host = AppModel.shared.host
        switch host.prepareToQuit(confirmCancellation: confirmCancellation, chooseAction: chooseAction) {
        case .cancel:
            Self.cancelUnattendedQuit()
            return .terminateCancel
        case .retryWhenIdle:
            Task {
                await host.waitForWorkOnMachineFiles()
                Self.terminate()
            }
            return .terminateCancel
        case .now:
            return .terminateNow
        case .afterStopping(let task):
            Task {
                await task.value
                sender.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
    }

    private func confirmCancellation(of work: MachineHost.QuitWork) -> Bool {
        let alert = NSAlert()
        switch work {
        case .moves(let moving):
            alert.messageText = moving.count == 1
                ? "“\(moving[0].name)” is still being moved."
                : "\(moving.count) virtual machines are still being moved."
            alert.informativeText = "If you quit now, the move is cancelled and the virtual machine stays where it was."
        case .conversions(let converting):
            alert.messageText = converting.count == 1
                ? "The disk of “\(converting[0].name)” is still being converted."
                : "The disks of \(converting.count) virtual machines are still being converted."
            alert.informativeText = "If you quit now, the conversion is cancelled and the disk stays as it was."
        case .templateSaves(let saving):
            alert.messageText = saving.count == 1
                ? "“\(saving[0].name)” is still being saved as a template."
                : "\(saving.count) virtual machines are still being saved as templates."
            alert.informativeText = "If you quit now, the template isn't saved. The virtual machine stays as it is."
        case .creations(let creating):
            alert.messageText = creating.count == 1
                ? "“\(creating[0].name)” is still being created."
                : "\(creating.count) virtual machines are still being created."
            alert.informativeText = "If you quit now, this is cancelled. A download carries on where it stopped the next time you create the virtual machine; an installation starts over."
        }
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func chooseAction(for active: [VirtualMachine]) -> MachineHost.QuitAction? {
        let alert = NSAlert()
        alert.messageText = active.count == 1
            ? "“\(active[0].name)” is still running."
            : "\(active.count) virtual machines are still running."
        alert.informativeText = "Suspend saves their state so they pick up where they left off. Shut Down turns them off without saving state; a virtual machine without the guest tools is stopped at once."
        if active.contains(where: { !$0.usbDevices.isEmpty }) {
            alert.informativeText += " Either way their USB devices go back to this Mac, as if they were pulled out of the virtual machine."
        }
        alert.addButton(withTitle: "Suspend and Quit")
        if active.contains(where: { !$0.canSuspend }) {
            alert.buttons.first?.isEnabled = false
            alert.informativeText = "A running virtual machine uses GPU acceleration and can't be suspended. Shut down the virtual machines before quitting."
        }
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Shut Down and Quit")

        switch alert.runModal() {
        case .alertFirstButtonReturn: return .suspend
        case .alertThirdButtonReturn: return .shutDown
        default: return nil
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        let model = AppModel.shared
        model.stopControlServer()
        model.host.finishQuit()
    }

    /// Opening a `.swiftvm` bundle from Finder adds it to the library, and shows its window: the panel in
    /// the menu bar, where it is listed from now on, isn't open to show that anything happened.
    func application(_ application: NSApplication, open urls: [URL]) {
        let model = AppModel.shared
        for url in urls where url.pathExtension == VMBundle.pathExtension {
            guard let machine = model.host.openMachine(at: url) else { continue }
            // The app may have been opened with the machine, and then can't open a window yet.
            model.windows.whenReady { model.windows.showMachine(machine.id) }
        }
    }
}
