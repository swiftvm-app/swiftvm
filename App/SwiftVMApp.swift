import SwiftUI
import SwiftVMProtocol

/// The app lives in the menu bar: its item there is always on the screen, and every window is opened
/// from it or for it. No window opens at launch unless someone asked for one.
struct SwiftVMApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel.shared

    var body: some Scene {
        // With a binding, because without one SwiftUI quits the app when the item is dragged out of the
        // menu bar. The model puts the item back instead.
        MenuBarExtra(isInserted: Binding(get: { model.isMenuBarItemInserted }, set: { model.isMenuBarItemInserted = $0 })) {
            MenuBarPanel()
                .environment(model)
                .environment(model.client)
        } label: {
            MenuBarItem()
                .environment(model)
                .environment(model.client)
        }
        .menuBarExtraStyle(.window)

        WindowGroup(id: WindowID.machine, for: UUID.self) { $machineID in
            MachineWindow(machineID: machineID)
                .environment(model)
                .modifier(DaemonStatus())
                .environment(model.client)
                .background(WindowSpaces(id: WindowID.machine, machineID: machineID))
        }
        .defaultSize(width: 1280, height: 832)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)
        .commands {
            MachineCommands()
        }

        Window("New Virtual Machine", id: WindowID.newMachine) {
            NewMachineWindow()
                .environment(model)
                .modifier(DaemonStatus())
                .environment(model.client)
                .background(WindowSpaces(id: WindowID.newMachine))
        }
        .auxiliaryWindow()

        WindowGroup(id: WindowID.machineSettings, for: UUID.self) { $machineID in
            MachineSettingsWindow(machineID: machineID)
                .environment(model)
                .modifier(DaemonStatus())
                .environment(model.client)
                .background(WindowSpaces(id: WindowID.machineSettings, machineID: machineID))
        }
        .auxiliaryWindow()
        .settingsWindow()

        WindowGroup(id: WindowID.snapshots, for: UUID.self) { $machineID in
            SnapshotsWindow(machineID: machineID)
                .environment(model)
                .modifier(DaemonStatus())
                .environment(model.client)
                .background(WindowSpaces(id: WindowID.snapshots, machineID: machineID))
        }
        .auxiliaryWindow()

        Window("Templates", id: WindowID.templates) {
            TemplatesView()
                .environment(model)
                .modifier(DaemonStatus())
                .environment(model.client)
                .background(WindowSpaces(id: WindowID.templates))
        }
        .auxiliaryWindow()

        // A window like the others rather than a Settings scene: it is opened from the menu bar panel,
        // by the same means as every other window.
        Window("\(AppIdentity.current.name) Settings", id: WindowID.settings) {
            AppSettingsView()
                .environment(model)
                .modifier(DaemonStatus())
                .environment(model.client)
                .background(WindowSpaces(id: WindowID.settings))
        }
        .auxiliaryWindow()
        .settingsWindow()
    }
}

/// Keep partially completed forms in place while the daemon reconnects.
private struct DaemonStatus: ViewModifier {
    @Environment(ClientModel.self) private var client

    func body(content: Content) -> some View {
        let status = client.connectionStatus
        content
            .disabled(status != nil)
            .overlay {
                if let status {
                    ContentUnavailableView(status, systemImage: "network.slash",
                                           description: Text(client.connectionError?.message ?? ""))
                        .background(.background)
                }
            }
    }
}

private extension Scene {
    /// A window that is as large as what it shows, is opened when asked for and at no other time, and
    /// adds no menu command of its own: the app's menus and the menu bar panel have theirs.
    func auxiliaryWindow() -> some Scene {
        windowResizability(.contentSize)
            .restorationBehavior(.disabled)
            .defaultLaunchBehavior(.suppressed)
            .commandsRemoved()
    }

    /// A window of settings, laid out as System Settings is: its sidebar goes up to the top, with the
    /// window's buttons on it, and no title bar runs across the sidebar and the page.
    func settingsWindow() -> some Scene {
        windowStyle(.hiddenTitleBar)
    }
}
