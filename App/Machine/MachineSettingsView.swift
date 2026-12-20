import SwiftUI
import SwiftVMProtocol

/// The panes of a machine's settings.
nonisolated enum MachineSettingsPane: String, SettingsPane {
    case general, hardware, storage, sharing, network, ssh, usb, keyboard, automation, startup

    /// The panes for a machine with this configuration, when the app can take USB devices as `usb` says.
    static func panes(for configuration: VMConfiguration, usb: HostSnapshot.USB.Availability) -> [Self] {
        var panes: [Self] = [.general, .hardware, .storage, .sharing, .network, .ssh]
        // A copy that isn't signed for USB devices has none to show, but a machine may have been
        // told elsewhere to take some by itself, and that can be taken back here.
        // QEMU isn't handed USB devices: only the Virtualization framework's machines take them.
        if configuration.engine == .virtualization, usb != .notSigned || !configuration.usb.autoConnect.isEmpty {
            panes.append(.usb)
        }
        panes += [.keyboard, .automation]
        // Secure Boot, Rosetta and nested virtualization are Apple's virtualization's. A Linux machine
        // with graphics acceleration runs on QEMU, which has none of them. Windows has its TPM.
        if (configuration.os.family == .linux && configuration.engine == .virtualization) || configuration.os.family == .windows {
            panes.append(.startup)
        }
        return panes
    }

    var title: String {
        switch self {
        case .general: "General"
        case .hardware: "Hardware"
        case .storage: "Storage"
        case .sharing: "Sharing"
        case .network: "Network"
        case .ssh: "SSH"
        case .usb: "USB Devices"
        case .keyboard: "Keyboard"
        case .automation: "Automation"
        case .startup: "Startup"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape.fill"
        case .hardware: "cpu.fill"
        case .storage: "internaldrive.fill"
        case .sharing: "folder.fill"
        case .network: "network"
        case .ssh: "apple.terminal.fill"
        case .usb: "cable.connector"
        case .keyboard: "keyboard.fill"
        case .automation: "wand.and.sparkles"
        case .startup: "power"
        }
    }

    var tint: Color {
        switch self {
        case .general, .keyboard: .gray
        case .hardware: .blue
        case .storage: .indigo
        case .sharing: .teal
        case .network: .green
        case .ssh: Color(white: 0.22)
        case .usb: .orange
        case .automation: .purple
        case .startup: .red
        }
    }

    var summary: String {
        switch self {
        case .general: "The name of the virtual machine, its system, and where it is kept."
        case .hardware: "Processors, memory, display and sound."
        case .storage: "The disk, and disc and disk images plugged in as drives."
        case .sharing: "Folders and the clipboard shared with this Mac."
        case .network: "The network connection, and ports forwarded from this Mac."
        case .ssh: "How ssh and swiftvm reach the virtual machine."
        case .usb: "USB devices of this Mac that the virtual machine uses."
        case .keyboard: "Where system shortcuts go while the virtual machine has focus."
        case .automation: "What the swiftvm command may do in the virtual machine."
        case .startup: "How the virtual machine starts its system."
        }
    }
}

/// A machine can keep a bridge chosen in another copy of SwiftVM, even when this one can't use it.
nonisolated enum MachineNetworkOptions: Equatable {
    case sharedOnly
    case switchToShared(from: String)
    case sharedAndBridged

    init(for interface: NetworkInterfaceConfiguration, canBridge: Bool) {
        if canBridge {
            self = .sharedAndBridged
        } else if let identifier = interface.bridgedInterfaceIdentifier {
            self = .switchToShared(from: identifier)
        } else {
            self = .sharedOnly
        }
    }
}

/// Per-machine settings. Hardware changes apply the next time the machine starts; sharing and the network
/// cable apply immediately.
struct MachineSettingsView: View {
    let machine: MachineSnapshot
    @Environment(ClientModel.self) private var client
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var selection = MachineSettingsPane.general
    @State private var name: String?
    @State private var sshAlias: String?
    @State private var sshUser: String?
    @State private var sshPort: String?
    /// What is wrong with the SSH name or port that was typed, while something is.
    @State private var sshProblem: String?
    @State private var macAddress: String?
    @State private var macAddressProblem: String?
    @State private var isResizingDisk = false
    @State private var isChangingCompression = false
    @State private var isChangingLock = false
    @State private var refreshedInterfaces: [ControlResponse.NetworkInterface]?
    @State private var pendingEdit: Task<Void, Never>?
    @State private var isClosing = false
    @State private var isPresented = false

    private var configuration: VMConfiguration { machine.configuration }
    private var isActive: Bool { machine.state != .stopped }

    private var panes: [MachineSettingsPane] {
        MachineSettingsPane.panes(for: configuration, usb: client.host?.usb.availability ?? .notSigned)
    }

    var body: some View {
        SettingsSplitView(panes: panes, selection: $selection) {
            sidebarHeader
        } detail: { pane in
            VStack(spacing: 0) {
                SettingsPage(pane: pane) {
                    content(for: pane)
                }
                Divider()
                bottomBar
            }
        }
        .frame(width: 780, height: 580)
        .disabled(isClosing)
        .onAppear { isPresented = true }
        // What was typed in a pane is saved when another one is chosen, as its fields are gone then.
        .onChange(of: selection) { commitTextFields() }
        // A pane that is no longer on offer, as USB devices may stop being, gives way to the first one.
        .onChange(of: panes) {
            if !panes.contains(selection) {
                selection = .general
            }
        }
        // In a window of their own the settings can be closed without Done. What was typed is kept all
        // the same, as far as it can be.
        .onDisappear {
            isPresented = false
            if !isClosing { commitTextFields() }
        }
    }

    /// The machine the settings are for, above the panes.
    private var sidebarHeader: some View {
        HStack(spacing: 10) {
            OSGlyph(os: configuration.os, size: 36, isLit: machine.state.isActive)
            VStack(alignment: .leading, spacing: 2) {
                Text(machine.name)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(configuration.os.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                HStack(spacing: 4) {
                    Circle()
                        .fill(stateColor)
                        .frame(width: 6, height: 6)
                    Text(machine.state.label)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .accessibilityElement(children: .combine)
    }

    private var stateColor: Color {
        switch machine.state {
        case .running: .green
        case .stopped: .secondary.opacity(0.5)
        case .paused, .suspended: .yellow
        case .starting, .restoring, .suspending, .stopping: .orange
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            if isActive {
                Label("Changes to hardware apply after the virtual machine is shut down and started again.", systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button("Done") {
                // What can't be saved as it is typed stays on the screen to be put right.
                commitTextFields(closing: true)
            }
            .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    @ViewBuilder
    private func content(for pane: MachineSettingsPane) -> some View {
        switch pane {
        case .general:
            generalSection
        case .hardware:
            resourcesSection
            displaySection
            soundSection
        case .storage:
            diskSection
            drivesSection
        case .sharing:
            sharingSection
            clipboardSection
        case .network:
            networkSection
            if !configuration.networkInterfaces.isEmpty {
                portForwardingSection
            }
        case .ssh:
            sshSection
        case .usb:
            usbSection
        case .keyboard:
            keyboardSection
        case .automation:
            automationSection
            lockSection
        case .startup:
            bootSection
        }
    }

    // MARK: General

    private var generalSection: some View {
        Section {
            TextField("Name", text: text($name, configuration.name))
                .onSubmit { commitTextFields() }
            LabeledContent("System", value: configuration.os.summary)
            LabeledContent("Location") {
                HStack {
                    Button(URL(filePath: machine.bundlePath).abbreviatedPath) {
                        model.revealInFinder(machine)
                    }
                    .buttonStyle(.link)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help("Show in Finder")
                    if machine.activity == .moving {
                        // To another disk the machine is copied, which takes as long as its disks are full.
                        ProgressView(value: machine.activityProgress)
                            .controlSize(.small)
                            .frame(width: 64)
                            .accessibilityLabel("Moving the virtual machine")
                        Button("Cancel") { client.perform(.cancelMove, on: machine) }
                    } else {
                        Button("Move…", action: chooseLocation)
                            .disabled(machine.state != .stopped || machine.activity != nil)
                            .help(machine.state == .stopped
                                ? "Move the virtual machine to another folder or disk"
                                : "Shut down the virtual machine to move it")
                    }
                }
            }
        }
    }

    /// Asks for the folder to move the machine into, and moves it there.
    private func chooseLocation() {
        let current = URL(filePath: machine.bundlePath).deletingLastPathComponent()
        guard let folder = FolderPanel.choose(
            message: "Choose the folder to move “\(machine.name)” into. On another disk this copies the virtual machine, which can take a while.",
            prompt: "Move", startingAt: current
        ) else { return }
        client.perform(.init(command: .move, machine: machine.id.uuidString, location: folder.path),
                       failure: "Couldn't move “\(machine.name)”")
    }

    // MARK: Hardware

    private var resourcesSection: some View {
        Section("Processor and Memory") {
            Stepper(value: binding(configuration.cpuCount, \.cpuCount), in: 1...(client.host?.cpuCount ?? configuration.cpuCount)) {
                LabeledContent("Processors", value: "\(configuration.cpuCount)")
            }
            LabeledContent("Memory") {
                HStack {
                    Slider(value: memoryBinding, in: 1...Double((client.host?.maximumGuestMemorySize ?? configuration.memorySize) >> 30), step: 1)
                        .accessibilityLabel("Memory")
                        .accessibilityValue(Formatting.bytes(configuration.memorySize))
                    Text(Formatting.bytes(configuration.memorySize))
                        .monospacedDigit()
                        .frame(width: 56, alignment: .trailing)
                }
            }
        }
        .disabled(isActive)
    }

    private var displaySection: some View {
        Section("Display") {
            Toggle("Resize Display with Window", isOn: binding(configuration.display.automaticallyResizes, \.automaticallyResizes))
            if !configuration.display.automaticallyResizes {
                // A display that doesn't follow the window has a size of its own.
                Picker("Resolution", selection: resolutionBinding) {
                    ForEach(DisplayResolution.choices(for: configuration)) { resolution in
                        Text(resolution.label(for: configuration)).tag(resolution)
                    }
                }
            }
        }
        .disabled(isActive)
    }

    private var soundSection: some View {
        Section("Sound") {
            Toggle("Sound Output", isOn: binding(configuration.audio.outputEnabled, \.outputEnabled))
            // QEMU's sound card only plays.
            if configuration.engine != .qemu {
                Toggle("Microphone", isOn: binding(configuration.audio.inputEnabled, \.inputEnabled))
            }
        }
        .disabled(isActive)
    }

    // MARK: Storage

    private var diskSection: some View {
        Section {
            LabeledContent("Size") {
                HStack {
                    Text("\(Formatting.bytes(machine.allocatedDiskSize)) used of \(Formatting.bytes(configuration.totalDiskCapacity))")
                    Button("Resize…") { isResizingDisk = true }
                        .disabled(machine.state != .stopped || machine.activity != nil || configuration.systemDisk == nil)
                        .help(machine.state == .stopped ? "Make the disk larger" : "Shut down the virtual machine to resize its disk")
                        .popover(isPresented: $isResizingDisk, arrowEdge: .bottom) {
                            ResizeDiskView(machine: machine)
                        }
                }
            }
            if configuration.supportsDiskCompression {
                LabeledContent("Compression") {
                    HStack {
                        Text(isDiskCompressed ? "On" : "Off")
                        if machine.activity == .convertingDisk {
                            // All of the disk is written out anew, which takes as long as there is on it.
                            ProgressView(value: machine.activityProgress)
                                .controlSize(.small)
                                .frame(width: 64)
                                .accessibilityLabel("Converting the disk")
                            Button("Cancel") { client.perform(.cancelConversion, on: machine) }
                                .accessibilityLabel("Cancel converting the disk")
                        } else {
                            Button(isDiskCompressed ? "Turn Off…" : "Turn On…") { isChangingCompression = true }
                                .accessibilityLabel(isDiskCompressed ? "Turn off compression" : "Turn on compression")
                                .disabled(machine.state != .stopped || machine.activity != nil)
                                .help(machine.state == .stopped
                                    ? (isDiskCompressed ? "Keep the disk as an ordinary disk image again, without compressing it" : "Keep the disk compressed, usually in less than half the space")
                                    : "Shut down the virtual machine to change how its disk is kept")
                                .popover(isPresented: $isChangingCompression, arrowEdge: .bottom) {
                                    CompressDiskView(machine: machine)
                                }
                        }
                    }
                }
            }
        } header: {
            Text("Disk")
        } footer: {
            Text("The disk only takes up what the guest has written to it.")
        }
    }

    private var drivesSection: some View {
        Section {
            RemovableDrivesEditor(machine: machine)
        } header: {
            Text("Disc and Disk Images")
        } footer: {
            Text("Disc and disk images are plugged in as USB drives and can be changed while the virtual machine runs.")
        }
    }

    private var isDiskCompressed: Bool {
        configuration.systemDisk?.format == .compressed
    }

    // MARK: Sharing

    private var sharingSection: some View {
        Section {
            SharedFoldersEditor(machine: machine)
        } header: {
            Text("Shared Folders")
        } footer: {
            if configuration.os.family == .windows, configuration.networkInterfaces.first?.usesSharedNetwork == false {
                Text("Windows shared folders require Shared (NAT) networking.")
            } else {
                SharedFoldersGuestHint(configuration: configuration, isMountedByAgent: machine.hasAgentMountedSharedFolders)
            }
        }
    }

    private var clipboardSection: some View {
        Section {
            Toggle("Share Clipboard", isOn: binding(configuration.clipboard.isShared, \.sharesClipboard))
                // Linux on Apple's backend shares through a device; the other guests use their agent.
                .disabled(configuration.os.family == .linux && configuration.engine == .virtualization && isActive)
        } header: {
            Text("Clipboard")
        } footer: {
            Text("Text you copy on this Mac can be pasted in the virtual machine, and the other way round. This needs the guest tools in the virtual machine.")
        }
    }

    // MARK: Network

    private var networkSection: some View {
        let canBridge = client.host?.isBridgingEntitled == true
        let bridgeInterfaces = refreshedInterfaces ?? client.host?.bridgedInterfaces ?? []
        return Section {
            if let interface = configuration.networkInterfaces.first {
                switch MachineNetworkOptions(for: interface, canBridge: canBridge) {
                case .sharedOnly:
                    LabeledContent("Network", value: "Shared (NAT)")
                case .switchToShared(let identifier):
                    LabeledContent("Network", value: "Bridged: \(identifier) (unavailable)")
                    Button("Switch to Shared (NAT)") { networkBinding.wrappedValue = "" }
                        .disabled(isActive || machine.activity != nil)
                case .sharedAndBridged:
                    Picker("Network", selection: networkBinding) {
                        Text("Shared (NAT)").tag("")
                        ForEach(bridgeInterfaces, id: \.identifier) { host in
                            Text("Bridged: \(host.name) (\(host.identifier))").tag(host.identifier)
                        }
                        if let selected = interface.bridgedInterfaceIdentifier,
                           !bridgeInterfaces.contains(where: { $0.identifier == selected }) {
                            Text("Bridged: \(selected) (unavailable)").tag(selected)
                        }
                    }
                    .disabled(isActive || machine.activity != nil)
                    Button("Refresh Interfaces", action: refreshInterfaces)
                        .onAppear(perform: refreshInterfaces)
                }
                Toggle("Connected", isOn: Binding(get: { interface.isConnected }, set: { connected in
                    client.perform(.init(command: connected ? .plug : .unplug, machine: machine.id.uuidString),
                                   failure: "Couldn't change the network connection")
                }))
                LabeledContent("IP Address", value: machine.address
                    ?? (interface.usesSharedNetwork ? "Assigned when the machine starts" : "Assigned by your LAN"))
                if isActive || machine.activity != nil {
                    LabeledContent("MAC Address", value: interface.macAddress)
                        .textSelection(.enabled)
                } else {
                    TextField("MAC Address", text: text($macAddress, interface.macAddress), prompt: Text("02:1a:2b:3c:4d:5e"))
                        .onSubmit { commitTextFields() }
                }
            } else {
                Text("This virtual machine has no network interface.")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Connection")
        } footer: {
            if let macAddressProblem {
                Text(macAddressProblem).foregroundStyle(.red)
            }
            if canBridge {
                Text("Bridged networking gives the guest its own address on your LAN. Choose Ethernet for local device discovery.")
            } else {
                Text("This copy of SwiftVM was signed without permission to use bridged networking.")
            }
            Text("Shut down the machine before changing networks or its MAC address. Changing the MAC address may also require updating network settings inside the guest.")
        }
    }

    private func refreshInterfaces() {
        Task {
            do {
                refreshedInterfaces = try await client.connection.send(.init(command: .networkInterfaces)).networkInterfaces
            } catch {
                client.report(.init(title: "Couldn't refresh network interfaces", message: error.localizedDescription), for: machine.id)
            }
        }
    }

    private var networkBinding: Binding<String> {
        Binding(
            get: { configuration.networkInterfaces.first?.bridgedInterfaceIdentifier ?? "" },
            set: { identifier in
                update("Couldn't change the network") { $0.bridgedInterfaceIdentifier = identifier }
            }
        )
    }

    private var portForwardingSection: some View {
        Section {
            PortForwardsEditor(machine: machine)
        } header: {
            Text("Port Forwarding")
        } footer: {
            Text("A forwarded port makes a service in the guest reachable as localhost on this Mac, for example localhost:8080 for a web server on port 80. The guest can always be reached at its own address without forwarding.")
        }
    }

    // MARK: SSH

    private var sshSection: some View {
        Section {
            TextField("Name", text: text($sshAlias, configuration.ssh.alias))
                .onSubmit { commitTextFields() }
                .help("The name that ssh and swiftvm reach this virtual machine by")
            TextField("User", text: text($sshUser, configuration.ssh.user), prompt: Text(NSUserName()))
                .onSubmit { commitTextFields() }
            TextField("Port", text: text($sshPort, String(configuration.ssh.port)), prompt: Text("22"))
                .onSubmit { commitTextFields() }
            if let command = machine.sshCommand {
                LabeledContent("Connect") {
                    Text(command)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                }
            }
        } footer: {
            if let sshProblem {
                Text(sshProblem).foregroundStyle(.red)
            } else if client.host?.isSSHIncludeInstalled != true {
                Text("Turn on “Add machines to ~/.ssh/config” in the Network pane of \(AppIdentity.current.name) Settings to connect with just “ssh \(configuration.ssh.alias)”.")
            }
        }
    }

    // MARK: USB, keyboard, automation and startup

    private var usbSection: some View {
        Section {
            USBDevicesEditor(machine: machine)
        } footer: {
            USBDevicesFootnote()
        }
    }

    private var keyboardSection: some View {
        Section {
            Toggle("Send System Shortcuts to the Guest", isOn: binding(configuration.keyboard.capturesSystemKeys, \.capturesSystemKeys))
        } footer: {
            Text("Shortcuts such as Command-Tab and Command-Space go to the guest while its window has focus. Turn this off to keep them for your Mac.")
        }
    }

    private var automationSection: some View {
        Section {
            Toggle("Allow Automation", isOn: binding(configuration.automation.isAllowed, \.allowsAutomation))
        } footer: {
            Text("AI agents and scripts see and work the virtual machine's desktop with swiftvm control <machine>, at a login screen too, and run commands in it with swiftvm exec. For agents: swiftvm skill and swiftvm mcp.")
        }
    }

    /// Locking is up to the guest, whose tools say whether they can.
    @ViewBuilder
    private var lockSection: some View {
        if configuration.os.family == .macOS {
            let canLock = machine.offersLock
            Section {
                LabeledContent("Locked Against This Mac") {
                    HStack {
                        if canLock {
                            Text(machine.isLocked ? "Locked" : "Not locked")
                                .foregroundStyle(.secondary)
                        }
                        Button(machine.isLocked ? "Unlock…" : "Lock…") { isChangingLock = true }
                            .disabled(!canLock)
                            .popover(isPresented: $isChangingLock, arrowEdge: .bottom) {
                                LockMachineView(machine: machine)
                            }
                    }
                }
            } footer: {
                Text(canLock
                    ? "A locked guest takes no commands from this Mac, isn't worked with swiftvm control, and asks for a password over SSH. Unlocking takes the password of an account that administers it."
                    : "To lock the guest against this Mac, start the virtual machine with guest tools 1.8 or later.")
            }
        }
    }

    @ViewBuilder
    private var bootSection: some View {
        if configuration.os.family == .windows {
            windowsBootSection
        } else {
            linuxBootSection
        }
    }

    private var windowsBootSection: some View {
        Section {
            Toggle("TPM 2.0", isOn: binding(configuration.boot.tpm, \.tpm))
        } footer: {
            Text("Windows 11 and some apps look for a TPM. What it holds stays in the virtual machine, and goes with its snapshots and copies. BitLocker can't use it yet.")
        }
        .disabled(isActive)
    }

    private var linuxBootSection: some View {
        Section {
            // Secure Boot takes macOS 27. A machine that has it on can have it turned off on an older Mac.
            if Self.isSecureBootSupported || configuration.boot.secureBoot {
                Toggle("Secure Boot", isOn: binding(configuration.boot.secureBoot, \.secureBoot))
            }
            Toggle("Rosetta for x86-64 Programs", isOn: binding(configuration.boot.rosetta, \.rosetta))
            // A machine copied from a Mac that has it can have it turned off on one that hasn't.
            if client.host?.isNestedVirtualizationSupported == true || configuration.boot.nestedVirtualization {
                Toggle("Nested Virtualization", isOn: binding(configuration.boot.nestedVirtualization, \.nestedVirtualization))
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if Self.isSecureBootSupported {
                    Text("Secure Boot only starts systems signed with Microsoft's UEFI keys, which most major distributions are.")
                } else if configuration.boot.secureBoot {
                    Text("Secure Boot takes macOS 27 or later on this Mac. Turn this off to start the machine here.")
                        .foregroundStyle(.red)
                }
                if client.host?.isNestedVirtualizationSupported == true {
                    Text("Nested Virtualization gives the guest KVM, so that it can run virtual machines of its own.")
                } else if configuration.boot.nestedVirtualization {
                    Text("This Mac can't run virtual machines inside a virtual machine: that takes an M3 or later. Turn this off to start the machine here.")
                        .foregroundStyle(.red)
                }
            }
        }
        .disabled(isActive)
    }

    private static var isSecureBootSupported: Bool {
        if #available(macOS 27, *) { true } else { false }
    }

    // MARK: Editing

    private typealias Changes = ControlRequest.ConfigurationChanges

    private var memoryBinding: Binding<Double> {
        Binding(
            get: { Double(configuration.memorySize >> 30) },
            set: { newValue in update { $0.memoryGigabytes = Int(newValue) } }
        )
    }

    private func binding<Value>(_ value: Value, _ field: WritableKeyPath<Changes, Value?>) -> Binding<Value> {
        Binding(get: { value }, set: { newValue in update { $0[keyPath: field] = newValue } })
    }

    private var resolutionBinding: Binding<DisplayResolution> {
        Binding(
            get: { DisplayResolution(configuration.display) },
            set: { newValue in
                update {
                    $0.widthInPixels = newValue.width
                    $0.heightInPixels = newValue.height
                }
            }
        )
    }

    /// Untouched fields follow the stream. Only a value typed here belongs in a settings request.
    private func text(_ draft: Binding<String?>, _ saved: String) -> Binding<String> {
        Binding(get: { draft.wrappedValue ?? saved }, set: { draft.wrappedValue = $0 })
    }

    /// Keep a slider drag and the final save in order even when requests use separate sockets.
    private func enqueue(_ edit: @escaping @MainActor () async -> Void) {
        pendingEdit = Task { [previous = pendingEdit] in
            await previous?.value
            await edit()
        }
    }

    private func update(_ title: String = "Couldn't save the settings", edit: (inout Changes) -> Void) {
        var changes = Changes()
        edit(&changes)
        enqueue { _ = await save(changes, title: title) }
    }

    private func commitTextFields(closing: Bool = false) {
        if closing { isClosing = true }
        enqueue {
            let fields = (name: name, alias: sshAlias, user: sshUser, port: sshPort, address: macAddress)
            var changes = Changes()
            changes.name = fields.name
            changes.sshUser = fields.user
            sshProblem = nil
            if let text = fields.port?.trimmingCharacters(in: .whitespaces) {
                changes.sshPort = text.isEmpty ? 22 : UInt16(text).flatMap { $0 > 0 ? $0 : nil }
                if changes.sshPort == nil { sshProblem = "The SSH port is a number from 1 to 65535." }
            }
            // An invalid alias or MAC address mustn't prevent the other edits from being saved.
            if await save(changes) {
                if name == fields.name { name = nil }
                if sshUser == fields.user { sshUser = nil }
                if sshPort == fields.port, sshProblem == nil { sshPort = nil }
            }
            var alias = Changes()
            alias.sshAlias = fields.alias
            if await save(alias), sshAlias == fields.alias { sshAlias = nil }
            macAddressProblem = nil
            var address = Changes()
            address.macAddress = fields.address
            if await save(address), macAddress == fields.address { macAddress = nil }
            if closing {
                if sshProblem == nil && macAddressProblem == nil {
                    dismiss()
                } else {
                    isClosing = false
                    selection = macAddressProblem == nil ? .ssh : .network
                }
            }
        }
    }

    private func save(_ changes: Changes, title: String = "Couldn't save the settings") async -> Bool {
        guard changes != Changes() else { return true }
        do {
            _ = try await client.connection.send(.init(command: .configure, machine: machine.id.uuidString, changes: changes))
            return true
        } catch {
            if isPresented, changes.macAddress != nil {
                macAddressProblem = error.localizedDescription
            } else if isPresented, changes.sshAlias != nil || changes.sshUser != nil || changes.sshPort != nil {
                sshProblem = error.localizedDescription
            } else {
                client.report(.init(title: title, message: error.localizedDescription), for: machine.id)
            }
            return false
        }
    }
}

/// A size for a guest's display that doesn't follow its window.
struct DisplayResolution: Hashable, Identifiable {
    var width: Int
    var height: Int

    var id: Self { self }

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    init(_ display: DisplayConfiguration) {
        self.init(width: display.widthInPixels, height: display.heightInPixels)
    }

    private static let standard = [
        (1280, 800), (1440, 900), (1680, 1050), (1920, 1080), (1920, 1200), (2560, 1440), (2560, 1600), (3840, 2160),
        (5120, 2880),
    ].map { DisplayResolution(width: $0.0, height: $0.1) }

    private static let windows = (standard + [DisplayResolution(width: 2880, height: 1800)]).sorted { $0.width < $1.width }

    /// A macOS guest draws at twice the size on a display as dense as its own, so its sizes are larger.
    private static let retina = [
        (2560, 1600), (2880, 1800), (3360, 2100), (3840, 2160), (3840, 2400), (5120, 2880),
    ].map { DisplayResolution(width: $0.0, height: $0.1) }

    /// The sizes on offer for a machine, with the one it has, whatever that is.
    static func choices(for configuration: VMConfiguration) -> [DisplayResolution] {
        let current = DisplayResolution(configuration.display)
        let offered = switch configuration.os.family {
        case .macOS: retina
        case .linux: standard
        case .windows: windows
        }
        return offered.contains(current) ? offered : [current] + offered
    }

    /// `1920 × 1200`, and for a macOS guest on a dense display what it looks like: `2560 × 1600 (looks like 1280 × 800)`.
    func label(for configuration: VMConfiguration) -> String {
        let pixels = "\(width) × \(height)"
        guard configuration.os.family == .macOS, configuration.display.pixelsPerInch >= 200 else { return pixels }
        return "\(pixels) (looks like \(width / 2) × \(height / 2))"
    }
}
