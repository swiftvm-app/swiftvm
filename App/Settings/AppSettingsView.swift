import SwiftUI
import SwiftVMProtocol

/// The panes of the app's settings.
nonisolated enum AppSettingsPane: String, SettingsPane {
    case general, storage, network, graphics, runners, commandLine

    var title: String {
        switch self {
        case .general: "General"
        case .storage: "Storage"
        case .network: "Network"
        case .graphics: "Graphics"
        case .runners: "GitHub Runners"
        case .commandLine: "Command Line"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape.fill"
        case .storage: "externaldrive.fill"
        case .network: "network"
        case .graphics: "square.stack.3d.up.fill"
        case .runners: "hammer.fill"
        case .commandLine: "apple.terminal.fill"
        }
    }

    var tint: Color {
        switch self {
        case .general: .gray
        case .storage: .blue
        case .network: .green
        case .graphics: .purple
        case .runners: .orange
        case .commandLine: Color(white: 0.22)
        }
    }

    var summary: String {
        switch self {
        case .general: "Updates, and what happens to virtual machines that are deleted."
        case .storage: "Where virtual machines, templates and downloaded images are kept."
        case .network: "The network virtual machines share, and reaching them with ssh."
        case .graphics: "Direct3D and OpenGL in Windows machines that draw with your Mac's GPU."
        case .runners: "Run the GitHub Actions jobs of your repositories on this Mac."
        case .commandLine: "Create, start and connect to virtual machines from Terminal."
        }
    }
}

/// App-wide settings.
struct AppSettingsView: View {
    @Environment(ClientModel.self) private var client

    var body: some View {
        if let host = client.host {
            AppSettingsForm(host: host)
        } else {
            ProgressView().frame(width: 720, height: 500)
        }
    }
}

private struct AppSettingsForm: View {
    let host: HostSnapshot
    @Environment(ClientModel.self) private var client
    @Environment(AppModel.self) private var model
    @State private var selection = AppSettingsPane.general
    @State private var tool: CommandLineTool?
    /// The link is being installed or removed, possibly with a password dialog on the screen.
    @State private var isChangingTool = false
    @State private var toolProblem: String?
    /// Why a folder that was chosen for machines, templates or downloads can't be used.
    @State private var storageProblem: String?
    /// Why D3DMetal or Rosetta couldn't be installed or removed.
    @State private var graphicsProblem: String?
    /// D3DMetal is being copied, or Rosetta installed.
    @State private var isChangingGraphics = false

    private var panes: [AppSettingsPane] {
        var panes: [AppSettingsPane] = [.general, .storage, .network]
        if host.qemu.canAccelerateWindowsGraphics {
            panes.append(.graphics)
        }
        if host.runners != nil {
            panes.append(.runners)
        }
        if model.commandLineToolURL != nil {
            panes.append(.commandLine)
        }
        return panes
    }

    var body: some View {
        SettingsSplitView(panes: panes, selection: $selection) { pane in
            SettingsPage(pane: pane) {
                content(for: pane)
            }
        }
        .frame(width: 720, height: 500)
        .onAppear {
            refresh()
        }
        // The link may have been changed from Terminal in the meantime, and Rosetta installed.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
    }

    @ViewBuilder
    private func content(for pane: AppSettingsPane) -> some View {
        switch pane {
        case .general:
            if UpdateService.shared.isAvailable {
                updatesSection
            }
            deletingSection
        case .storage:
            storageSection
        case .network:
            networkSection
            sshSection
        case .graphics:
            direct3D12Section
            direct3DSection
        case .runners:
            if let runners = host.runners {
                RunnersSettingsSection(runners: runners)
                RunnerImagesSection(images: runners.images)
            }
        case .commandLine:
            if let tool {
                commandLineSection(tool)
            }
        }
    }

    // MARK: General

    private var deletingSection: some View {
        Section {
            Toggle("Delete virtual machines immediately", isOn: Binding(
                get: { host.settings.deletesMachinesPermanently },
                set: { saveSetting(.setDeletesMachinesPermanently, $0) }
            ))
        } header: {
            Text("Deleting")
        } footer: {
            Text("A virtual machine that is deleted, here or with “swiftvm delete”, is removed with its disks and snapshots at once instead of moved to the Trash. Their space is free right away, and they can't be brought back.")
        }
    }

    private func refresh() {
        if let url = model.commandLineToolURL, !isChangingTool {
            Task { tool = await CommandLineTool.read(at: url) }
        }
        client.perform(.init(command: .refreshGraphics), failure: "Couldn't check Windows graphics")
    }

    private func saveSetting(_ command: ControlRequest.Command, _ enabled: Bool) {
        client.perform(.init(command: command, isOn: enabled), failure: "Couldn't save settings")
    }

    // MARK: Network

    private var networkSection: some View {
        Section("Shared Network") {
            LabeledContent("Address Range", value: host.subnet ?? "Unavailable")
            LabeledContent("This Mac", value: host.hostAddress ?? "Unavailable")
        }
    }

    private var sshSection: some View {
        Section {
            Toggle("Add machines to ~/.ssh/config", isOn: Binding(
                get: { host.isSSHIncludeInstalled },
                set: { client.perform(.init(command: .setSSHInclude, isOn: $0), failure: "Couldn't change ~/.ssh/config") }
            ))
        } header: {
            Text("SSH")
        } footer: {
            Text("Adds one Include line to your SSH configuration so every virtual machine is reachable by name, for example “ssh ubuntu-26-04”. Nothing else in the file is changed.")
        }
    }

    // MARK: Graphics

    private var graphics: HostSnapshot.WindowsGraphics { host.windowsGraphics }
    /// Whether this copy of the app's QEMU can run D3DMetal at all.
    private var canUseD3DMetal: Bool { host.qemu.canUseD3DMetal }

    private var direct3D12Section: some View {
        Section {
            LabeledContent("D3DMetal") {
                HStack {
                    Text(d3dMetalStatus).foregroundStyle(.secondary)
                    if graphics.d3dMetal == nil {
                        Button("Choose…", action: chooseD3DMetal)
                    } else {
                        Menu("Change") {
                            Button("Choose D3DMetal…", action: chooseD3DMetal)
                            Button("Remove") { changeGraphics(.init(command: .removeD3DMetal)) }
                        }
                        .fixedSize()
                        .accessibilityLabel("Change D3DMetal")
                    }
                }
                .disabled(isChangingGraphics || !canUseD3DMetal)
            }
            LabeledContent("Rosetta") {
                HStack {
                    Text(graphics.hasRosetta ? "Installed" : "Not installed").foregroundStyle(.secondary)
                    if !graphics.hasRosetta {
                        Button("Install…", action: installRosetta)
                            .disabled(isChangingGraphics || !canUseD3DMetal)
                    }
                }
            }
        } header: {
            Text("Direct3D 12 and OpenGL")
        } footer: {
            if let graphicsProblem {
                Text(graphicsProblem).foregroundStyle(.red)
            } else if !canUseD3DMetal {
                Text("This copy of SwiftVM was built without what runs D3DMetal, so Windows machines have Direct3D 11 only.")
            } else {
                Text("Windows machines get Direct3D 12, and OpenGL on top of it, from Apple's D3DMetal, which comes with the Game Porting Toolkit. Download the toolkit from developer.apple.com, open its disk image and the “Evaluation environment for Windows games” image inside it, and choose that one here: SwiftVM keeps a copy. D3DMetal runs under Rosetta. Machines use D3DMetal the next time they start; shut them down before you remove or replace it.")
            }
        }
    }

    private var direct3DSection: some View {
        Section {
            LabeledContent("Windows Machines Use", value: backendDescription)
            Toggle("Always use DXMT", isOn: Binding(
                get: { host.settings.prefersDXMT },
                set: { saveSetting(.setPrefersDXMT, $0) }
            ))
        } header: {
            Text("Direct3D")
        } footer: {
            Text("DXMT runs natively and has Direct3D 11 only. Turn this on if an app draws incorrectly with D3DMetal.")
        }
    }

    private var d3dMetalStatus: String {
        guard graphics.d3dMetal != nil else { return "Not installed" }
        return graphics.d3dMetalVersion.map { "Version \($0)" } ?? "Installed"
    }

    private var backendDescription: String {
        switch graphics.directXBackend {
        case .d3dMetal?: "D3DMetal: Direct3D 11 and 12"
        case .dxmt?: "DXMT: Direct3D 11"
        case nil: "No Direct3D"
        }
    }

    private func chooseD3DMetal() {
        guard let chosen = FolderPanel.choose(
            message: "Choose the Game Porting Toolkit's “Evaluation environment for Windows games” disk image, or the D3DMetal.framework in it.",
            startingAt: URL(fileURLWithPath: "/Volumes", isDirectory: true)
        ) else { return }
        changeGraphics(.init(command: .installD3DMetal, location: chosen.path))
    }

    private func installRosetta() {
        let alert = NSAlert()
        alert.messageText = "Install Rosetta?"
        alert.informativeText = "Rosetta lets your Mac run D3DMetal, whose code is for Intel processors. Installing it means you agree to Apple's software license agreement for Rosetta. macOS asks for an administrator's password."
        alert.addButton(withTitle: "Install")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        changeGraphics(.init(command: .installRosetta, isOn: true))
    }

    private func changeGraphics(_ request: ControlRequest) {
        isChangingGraphics = true
        graphicsProblem = nil
        Task {
            do {
                _ = try await client.connection.send(request)
            } catch {
                graphicsProblem = error.localizedDescription
            }
            isChangingGraphics = false
        }
    }

    // MARK: Storage

    private var storageSection: some View {
        Section {
            folderRow(
                "New Virtual Machines", folder: host.machinesDirectory,
                isDefault: host.machinesDirectory.path == host.defaultMachinesDirectory.path,
                message: "Choose the folder that new virtual machines are created in.",
                change: .setMachinesDirectory
            )
            folderRow(
                "Templates", folder: host.templatesDirectory,
                isDefault: host.templatesDirectory.path == host.defaultTemplatesDirectory.path,
                message: "Choose the folder that templates are kept in.",
                change: .setTemplatesDirectory
            )
            folderRow(
                "Downloaded Images", folder: host.settings.downloadsDirectory,
                isDefault: host.isUsingDefaultDownloadsDirectory,
                message: "Choose the folder that downloaded Linux images and macOS restore images are kept in.",
                change: .setDownloadsDirectory
            )
        } header: {
            Text("Folders")
        } footer: {
            if let storageProblem {
                Text(storageProblem).foregroundStyle(.red)
            } else {
                Text("Each folder can be on another disk. Virtual machines, templates and downloads that are there already stay where they are. To move a virtual machine, use Move… in its settings.")
            }
        }
    }

    /// One of the folders: where it is, which opens it in the Finder, and the way to another one.
    private func folderRow(
        _ title: String, folder: URL, isDefault: Bool, message: String, change: ControlRequest.Command
    ) -> some View {
        LabeledContent(title) {
            HStack {
                Button(folder.abbreviatedPath) {
                    showInFinder(folder)
                }
                .buttonStyle(.link)
                .lineLimit(1)
                .truncationMode(.middle)
                .help("Show in Finder")
                Menu("Change") {
                    Button("Choose Folder…") {
                        guard let chosen = FolderPanel.choose(message: message, startingAt: folder) else { return }
                        apply(change, chosen)
                    }
                    Button("Use the Default Folder") { apply(change, nil) }
                        .disabled(isDefault)
                }
                .fixedSize()
                .accessibilityLabel("Change the folder for \(title)")
            }
        }
    }

    private func apply(_ command: ControlRequest.Command, _ folder: URL?) {
        Task {
            do {
                _ = try await client.connection.send(.init(command: command, location: folder?.path))
                storageProblem = nil
            } catch {
                storageProblem = error.localizedDescription
            }
        }
    }

    private func showInFinder(_ folder: URL) {
        Task {
            do {
                try await Task.detached {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                }.value
                storageProblem = NSWorkspace.shared.open(folder) ? nil : "Couldn't open “\(folder.abbreviatedPath)”."
            } catch {
                storageProblem = error.localizedDescription
            }
        }
    }

    // MARK: Updates

    private var updatesSection: some View {
        Section {
            LabeledContent {
                Button("Check for Updates…") { UpdateService.shared.checkForUpdates() }
                    .disabled(!UpdateService.shared.canCheckForUpdates)
            } label: {
                HStack(spacing: 10) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 32, height: 32)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(AppIdentity.current.name)
                        Text("Version \(UpdateService.shared.version)")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Toggle("Automatically download and install updates", isOn: Binding(
                get: { UpdateService.shared.automaticallyDownloadsUpdates },
                set: { UpdateService.shared.setAutomaticallyDownloadsUpdates($0) }
            ))
        } header: {
            Text("Updates")
        } footer: {
            Text("An update is installed when \(AppIdentity.current.name) quits. If virtual machines are running then, you are asked what to do with them first, as you are whenever you quit.")
        }
    }

    // MARK: Command line tool

    private func commandLineSection(_ tool: CommandLineTool) -> some View {
        Section {
            LabeledContent {
                Button(tool.isInstalled ? "Uninstall…" : "Install Command Line Tool…") {
                    setToolInstalled(!tool.isInstalled, tool: tool)
                }
                .disabled(isChangingTool)
            } label: {
                Text("swiftvm")
                Text(tool.statusText)
            }
        } header: {
            Text("Command Line Tool")
        } footer: {
            if let toolProblem {
                Text(toolProblem).foregroundStyle(.red)
            } else {
                Text("The swiftvm tool creates, starts and connects to virtual machines from Terminal. Installing it puts a link in \(tool.folder), for which macOS may ask for an administrator's password. Then try “swiftvm help”.")
            }
        }
    }

    private func setToolInstalled(_ installed: Bool, tool: CommandLineTool) {
        isChangingTool = true
        toolProblem = nil
        Task {
            toolProblem = await tool.setInstalled(installed)
            self.tool = await CommandLineTool.read(at: tool.url)
            isChangingTool = false
        }
    }
}
