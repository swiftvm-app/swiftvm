import AppKit
import Observation
import SwiftVMProtocol
import VMDaemon

/// The app's windows and sessions, and the host they share.
@Observable
final class AppModel {
    static let shared: AppModel = {
        do {
            let tool = Bundle.main.bundleURL.appending(path: "Contents/Helpers/swiftvm")
            return AppModel(host: try MachineHost.forDaemon(program: tool))
        } catch {
            EntryPoint.cannotOpenLibrary(error)
        }
    }()

    let host: MachineHost
    let client: ClientModel

    /// Machines whose own window is open; their errors are shown there instead of in the menu bar panel.
    var openMachineWindows: Set<UUID> = []
    /// Machines in Seamless Mode, whose guest's windows are on the Mac one by one. The one used last is
    /// at the end.
    var seamlessMachineIDs: [UUID] = []
    @ObservationIgnored var seamlessSessions: [UUID: SeamlessSession] = [:]
    /// Whether the app's item is in the menu bar. It always is: with no window open the item is all there
    /// is of the app. macOS lets an item be dragged out of the menu bar all the same, so one that is
    /// taken out is put back.
    var isMenuBarItemInserted = true {
        didSet {
            guard !isMenuBarItemInserted else { return }
            Task { isMenuBarItemInserted = true }
        }
    }
    /// Whether the Templates window is open, or was just asked for. What goes wrong with saving a
    /// template is said there then, and otherwise wherever the machine's errors are.
    @ObservationIgnored var isShowingTemplates = false
    /// Opens the app's windows.
    @ObservationIgnored let windows = AppWindows()

    init(host: MachineHost) {
        self.host = host
        do {
            try host.startControlServer()
            client = ClientModel()
            Task { await client.connect() }
        } catch {
            NSLog("SwiftVM: control socket unavailable: \(error.localizedDescription)")
            client = ClientModel()
            _ = client.disconnected(error)
        }
        host.onGuestWindowsChange = { [weak self] machine in self?.seamlessSessions[machine.id]?.scheduleUpdate() }
        host.showMachine = { [windows] machine in windows.showMachine(machine.id, activatingApp: false) }
        client.onShutdownConfirmation = { [windows, weak client] id, confirmation in
            windows.whenReady {
                guard client?.machine(id: id)?.shutdownConfirmation == confirmation else { return }
                windows.showMachine(id, activatingApp: confirmation.interactive)
            }
        }
        host.isShowingModal = { NSApp.modalWindow != nil || NSApp.windows.contains { $0.attachedSheet != nil } }
        host.onQuitUnattended = { AppDelegate.quitUnattended() }
        host.initialWindowsDisplay = { SharpDisplay.configuration(startingAt: SharpDisplay.startingSize()) }
    }

    // T22 replaces this lookup when the display comes over XPC.
    func displayView(for id: UUID) -> NSView? {
        host.library.machine(id: id)?.displayView
    }

    func revealInFinder(_ machine: MachineSnapshot) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: machine.bundlePath)])
    }
}
