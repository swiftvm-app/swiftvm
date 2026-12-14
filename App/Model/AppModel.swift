import AgentControl
import AppKit
import FileSharing
import Installers
import Observation
import QEMUEngine
import SSHIntegration
import VMControl
import VMCore
import VMNetworking
import VZEngine

/// App-wide state: the machine library and the services machines depend on.
@Observable
final class AppModel {
    static let shared = AppModel()

    private let libraryOwnership: LibraryOwnership
    let library: VMLibrary
    /// The machines that were saved to make new machines from.
    let templates: VMTemplateLibrary
    /// Downloads Linux images and macOS restore images, into a folder the user can change.
    private(set) var downloader: ImageDownloader
    let sshWriter: SSHConfigWriter
    let keyManager = SSHKeyManager()
    /// Relays the ports that machines forward from this Mac.
    let portForwarder = PortForwarder()
    /// Passes copied text between this Mac and the guests that share their clipboard.
    let clipboardSharing = ClipboardSharing()
    /// Keeps guest tools installation from overlapping between the menus and command line.
    let guestToolsInstallation = GuestToolsInstallation()
    /// Hands the USB devices this Mac has given the app to guests.
    let usb = USBPassthrough()
    /// Serves shared folders to guests on QEMU, which map them as a drive over WebDAV.
    let sharedFolderServer = SharedFolderServer()
    /// Hears from macOS which USB devices those are.
    private let usbAccessories = USBAccessoryService()

    /// `nil` if the virtual network couldn't be set up; machines then can't start.
    private(set) var networkManager: NetworkManager?
    /// Hands each machine to its engine. The library only holds on to it weakly.
    private(set) var backendProvider: BackendRouter?
    /// Runs Windows guests, with the QEMU inside the app.
    private(set) var qemuProvider: QEMUBackendProvider?
    /// Where Windows machines that draw with the Mac's GPU replay their Direct3D.
    let windowsGraphics: WindowsGraphics

    /// Machines that are still being downloaded or prepared.
    var creations: [MachineCreation] = []
    /// Machines whose own window is open; their errors are shown there instead of in the menu bar panel.
    var openMachineWindows: Set<UUID> = []
    /// Machines in Seamless Mode, whose guest's windows are on the Mac one by one. The one used last is
    /// at the end.
    var seamlessMachineIDs: [UUID] = []
    @ObservationIgnored var seamlessSessions: [UUID: SeamlessSession] = [:]
    /// Machines whose guest is being asked to let the guest tools read its screen right now. The app
    /// uses the guest's mouse and keyboard for that, which two askers would do across each other.
    @ObservationIgnored var machinesBeingAllowed: Set<UUID> = []
    /// macOS machines whose first setup, from the SSH key to letting automation work the desktop, the
    /// app is still carrying out. `swiftvm wait` waits for it, so nothing else works the guest meanwhile.
    @ObservationIgnored var machinesBeingSetUp: Set<UUID> = []
    /// Why a new macOS machine's setup didn't let automation work its desktop, for `swiftvm wait` to say.
    @ObservationIgnored var automationSetupProblems: [UUID: String] = [:]
    /// What remembers each machine's desktop between one `swiftvm control` and the next.
    @ObservationIgnored var machineControllers: [UUID: (run: Int, controller: MachineController)] = [:]
    /// Whether the app's item is in the menu bar. It always is: with no window open the item is all there
    /// is of the app. macOS lets an item be dragged out of the menu bar all the same, so one that is
    /// taken out is put back.
    var isMenuBarItemInserted = true {
        didSet {
            guard !isMenuBarItemInserted else { return }
            Task { isMenuBarItemInserted = true }
        }
    }
    /// A problem that isn't tied to a single machine.
    var generalError: VMErrorInfo?
    /// What went wrong with a template, which the Templates window shows.
    var templateProblem: VMErrorInfo?
    /// Whether the Templates window is open, or was just asked for. What goes wrong with saving a
    /// template is said there then, and otherwise wherever the machine's errors are.
    @ObservationIgnored var isShowingTemplates = false
    /// Whether `~/.ssh/config` includes SwiftVM's generated hosts.
    private(set) var isSSHIncludeInstalled = false
    /// Addresses that running machines actually hold, by machine ID.
    private var observedAddresses: [UUID: String] = [:]
    /// The address each machine was last known to hold for certain: its agent said so, or it answered
    /// there. It outlives a stop, so that a machine that comes back is first looked for where it was.
    @ObservationIgnored private var lastSeenAddresses: [UUID: String] = [:]
    /// A machine owned by another library keeps its old reservation until we can change its settings.
    @ObservationIgnored private var pendingSubnets: [UUID: (from: IPv4Subnet, to: IPv4Subnet)] = [:]
    /// What the address monitor is waiting on between two rounds. Resuming it starts the next round early.
    @ObservationIgnored private var addressMonitorPause: CheckedContinuation<Void, Never>?
    /// Someone asked for another round while one was under way.
    @ObservationIgnored private var isAddressRefreshDue = false
    /// Opens the app's windows.
    @ObservationIgnored let windows = AppWindows()
    @ObservationIgnored private var controlServer: ControlServer?
    /// The last duplication that was started. Each waits for the one before it, so that two of them can't
    /// pick the same name or SSH alias for their copies.
    @ObservationIgnored var lastDuplication: Task<Void, Never>?
    /// A machine being prepared keeps its SSH alias until its task finishes, even if its row is dismissed.
    @ObservationIgnored var reservedAliases: Set<String> = []
    /// The moves to another folder that are under way, by machine, for calling one off.
    @ObservationIgnored var moves: [UUID: Task<Void, any Error>] = [:]
    /// The disks that are being converted, by machine, for calling one off.
    @ObservationIgnored var conversions: [UUID: Task<Void, any Error>] = [:]
    /// The templates that are being saved, by the machine each is saved from, for calling one off.
    @ObservationIgnored var templateSaves: [UUID: Task<VMTemplate, any Error>] = [:]
    /// Set once the app has agreed to quit for the command-line tool, where there is nobody to ask what
    /// to do with machines. See ``quitUnattended()``.
    @ObservationIgnored private(set) var isQuittingUnattended = false
    @ObservationIgnored private var unattendedQuitTimer: Timer?
    /// Set once the user has said how to quit with machines running, and those are being suspended or
    /// shut down. See ``closeDown()``.
    @ObservationIgnored private(set) var isClosingDown = false

    /// Where the folder for downloads is kept when it isn't the default one.
    private static let downloadsDirectoryKey = "downloadsDirectory"
    private static let deletesMachinesPermanentlyKey = "deletesMachinesPermanently"

    /// Machines that are deleted are removed for good at once, rather than moved to the Trash. Their
    /// space is free then, which matters with many machines made by agents and scripts.
    var deletesMachinesPermanently = UserDefaults.standard.bool(forKey: AppModel.deletesMachinesPermanentlyKey) {
        didSet { UserDefaults.standard.set(deletesMachinesPermanently, forKey: Self.deletesMachinesPermanentlyKey) }
    }

    private init() {
        do {
            libraryOwnership = try LibraryOwnership()
        } catch {
            EntryPoint.cannotOpenLibrary(error)
        }
        library = VMLibrary(rootDirectory: libraryOwnership.directory)
        templates = VMTemplateLibrary(rootDirectory: libraryOwnership.directory)
        downloader = ImageDownloader(
            cacheDirectory: UserDefaults.standard.string(forKey: Self.downloadsDirectoryKey)
                .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? ImageDownloader.defaultCacheDirectory
        )
        sshWriter = SSHConfigWriter(generatedConfigURL: library.rootDirectory.appending(path: "ssh_config"))
        windowsGraphics = WindowsGraphics(directory: library.rootDirectory.appending(path: "D3DMetal", directoryHint: .isDirectory))
        isSSHIncludeInstalled = sshWriter.isIncludeInstalled

        do {
            let networkManager = try NetworkManager(rootDirectory: library.rootDirectory)
            networkManager.planProvider = { [weak self] in self?.networkPlan() ?? NetworkPlan() }
            networkManager.onDefaultSubnetChange = { [weak self] previous, current in
                self?.remapReservedAddresses(from: previous, to: current)
            }
            let graphics = windowsGraphics
            let qemu = QEMUBackendProvider(
                networkManager: networkManager, installation: QEMUInstallation.inApp(),
                directXHost: { graphics.currentHost() }
            )
            let router = BackendRouter(providers: [
                .virtualization: VZBackendProvider(networkManager: networkManager, usbAccessories: usbAccessories),
                .qemu: qemu,
            ])
            router.prepareMachine = { [weak self] machine in
                try self?.applyPendingSubnet(to: machine)
                let configuration = machine.configuration
                guard configuration.os.family == .linux, configuration.installation.attachesSeedImage,
                      let address = configuration.networkInterfaces.first?.macAddress else { return }
                let seedURL = machine.bundle.seedImageURL
                guard FileManager.default.fileExists(atPath: seedURL.path) else { return }
                // A snapshot restores its old card, and a harness may have edited config.json directly.
                try await Task.detached {
                    try CloudInitSeed.updateNetwork(at: seedURL, macAddress: address)
                }.value
            }
            self.networkManager = networkManager
            self.qemuProvider = qemu
            self.backendProvider = router
            library.backendProvider = router
        } catch {
            generalError = VMErrorInfo(title: "Virtual networking isn't available", message: error.localizedDescription)
        }

        library.onChange = { [weak self] in
            self?.syncSSHConfiguration()
            self?.syncPortForwards()
            self?.syncSharedFolderServer()
            // Clipboard sharing may have been turned on or off for one of them.
            self?.syncClipboardSharing()
        }
        library.onGuestAgentChange = { [weak self] machine in self?.clipboardSharing.update(machine) }
        library.onGuestClipboard = { [weak self] machine, text in self?.clipboardSharing.guest(machine, didCopy: text) }
        library.onGuestClipboardRequest = { [weak self] machine in self?.clipboardSharing.guestWantsClipboard(machine) }
        library.onGuestWindowsChange = { [weak self] machine in self?.seamlessSessions[machine.id]?.scheduleUpdate() }
        library.sharedFoldersPlace = { [weak self] machine in self?.sharedFoldersPlace(for: machine) }
        library.onMachineResume = { [weak self] machine in self?.correctClock(of: machine) }
        library.onMachineStart = { [weak self] machine in self?.usb.machineDidStart(machine) }
        usb.machines = { [weak self] in self?.library.machines ?? [] }
        usbAccessories.onConnect = { [weak self] device in self?.usb.deviceDidConnect(device) }
        usbAccessories.onDisconnect = { [weak self] id in self?.usb.deviceDidDisconnect(id) }
        // A guest that says where it is doesn't have to wait for the next round to be believed.
        library.onGuestAddressesChange = { [weak self] _ in self?.refreshAddressesSoon() }
        // Whatever was being created when the app last quit can't be finished.
        library.removeStagedBundles()
        library.load()
        // Nothing is shown of a machine that an app before this one left running on QEMU as it crashed,
        // and its disk would be copied while it writes to it.
        let leftovers = library.machines.filter { $0.configuration.engine == .qemu }
        Task {
            for machine in leftovers where !machine.state.isActive {
                do {
                    try await QEMUBackend.endLeftover(of: machine.configuration, in: machine.bundle)
                } catch {
                    machine.lastError = VMErrorInfo(title: "Couldn't claim “\(machine.name)”", message: error.localizedDescription)
                }
            }
        }
        templates.removeUnfinished()
        templates.load()
        watchVolumes()
        // If the host has joined a network that collides with ours, move before any machine starts.
        networkManager?.relocateDefaultSubnetIfNeeded()
        startControlServer()
        startAddressMonitor()
        startUsageMonitor()
        startUSBDevices()
    }

    /// Looks at the library again whenever a disk is connected, taken away or renamed: machines and
    /// templates that are kept on it come and go with it.
    private func watchVolumes() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.library.load()
                    self?.templates.load()
                }
            }
        }
    }

    // MARK: Storage

    /// Has new machines created in `folder` from now on, or in the default folder again with `nil`.
    func setMachinesDirectory(_ folder: URL?) throws {
        try library.setMachinesDirectory(folder)
    }

    /// Keeps downloads in `folder` from now on, or in the default folder again with `nil`. What was
    /// downloaded before stays where it is: machines may have an installer disc from there plugged in.
    func setDownloadsDirectory(_ folder: URL?) throws {
        if let folder {
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            } catch {
                throw VMError.invalidConfiguration("Downloads can't be kept in “\((folder.path as NSString).abbreviatingWithTildeInPath)”: \(error.localizedDescription)")
            }
            UserDefaults.standard.set(folder.standardizedFileURL.path, forKey: Self.downloadsDirectoryKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.downloadsDirectoryKey)
        }
        downloader.cacheDirectory = folder?.standardizedFileURL ?? ImageDownloader.defaultCacheDirectory
    }

    var isUsingDefaultDownloadsDirectory: Bool {
        downloader.cacheDirectory.standardizedFileURL.path == ImageDownloader.defaultCacheDirectory.standardizedFileURL.path
    }

    /// Asks macOS which USB devices it has given the app, in a copy that is signed to be given any.
    private func startUSBDevices() {
        guard USBAccessoryService.isEntitled else {
            usb.availability = .notSigned
            return
        }
        Task {
            do {
                try await usbAccessories.start()
                usb.availability = .available
            } catch {
                usb.availability = .failed(error.localizedDescription)
            }
        }
    }

    /// Lets the `swiftvm` command-line tool drive the app.
    private func startControlServer() {
        do {
            controlServer = try ControlServer(
                ownership: libraryOwnership,
                handler: { [weak self] request in
                    await self?.handle(request) ?? .failure("\(AppIdentity.current.name) is shutting down.")
                },
                streamHandler: { [weak self] request in
                    await self?.openStream(request) ?? (.failure("\(AppIdentity.current.name) is shutting down."), nil)
                }
            )
        } catch {
            // The app works without the command-line tool; don't interrupt launch for this.
            NSLog("SwiftVM: control socket unavailable: \(error.localizedDescription)")
        }
    }

    func stopControlServer() {
        controlServer?.invalidate()
        controlServer = nil
    }

    // MARK: Networking

    /// The address reserved for every machine, applied when the default network is created.
    private func networkPlan() -> NetworkPlan {
        NetworkPlan(interfaces: library.machines.flatMap { reservedInterfaces(of: $0) })
    }

    func setNetwork(of machine: VirtualMachine, bridgedTo identifier: String?) throws {
        guard machine.state == .stopped, machine.activity == nil else {
            throw VMError.invalidConfiguration("Shut down the virtual machine before changing its network.")
        }
        guard let interface = machine.configuration.networkInterfaces.first else {
            throw VMError.invalidConfiguration("“\(machine.name)” has no network interface.")
        }
        if let identifier { _ = try BridgedNetworking.interface(named: identifier) }
        guard interface.bridgedInterfaceIdentifier != identifier else { return }
        let address = identifier == nil ? allocateAddress()?.description : nil
        try machine.updateConfiguration {
            $0.networkInterfaces[0].bridgedInterfaceIdentifier = identifier
            $0.networkInterfaces[0].ipv4Address = address
        }
        observedAddresses[machine.id] = nil
        lastSeenAddresses[machine.id] = nil
        syncSSHConfiguration()
        syncPortForwards()
    }

    /// Changes the network card's address for the next boot, keeping a cloud image's setup disc in step.
    func setMACAddress(_ value: String, for machine: VirtualMachine) throws {
        guard machine.state == .stopped, machine.activity == nil else {
            throw VMError.invalidConfiguration("Shut down the virtual machine and wait for its current work to finish before changing its MAC address.")
        }
        guard let interface = machine.configuration.networkInterfaces.first else {
            throw VMError.invalidConfiguration("“\(machine.name)” has no network interface.")
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let address = MACAddress(trimmed), address.description == trimmed.lowercased() else {
            throw VMError.invalidConfiguration("Enter six pairs of hexadecimal digits separated by colons, such as 02:1a:2b:3c:4d:5e.")
        }
        guard address.octets[0] & 1 == 0, address.octets.contains(where: { $0 != 0 }) else {
            throw VMError.invalidConfiguration("Use a nonzero unicast MAC address, not a multicast or broadcast address.")
        }
        guard MACAddress(interface.macAddress) != address else { return }
        for other in library.machines {
            let taken = other.configuration.networkInterfaces.enumerated().contains { index, interface in
                !(other.id == machine.id && index == 0) && MACAddress(interface.macAddress) == address
            }
            if taken {
                throw VMError.invalidConfiguration("That MAC address is already used by “\(other.name)”.")
            }
        }
        try machine.withPackageOwnership {
            let seedURL = machine.bundle.seedImageURL
            let seed = machine.configuration.os.family == .linux && machine.configuration.installation.attachesSeedImage
                && FileManager.default.fileExists(atPath: seedURL.path) ? try Data(contentsOf: seedURL) : nil
            do {
                if seed != nil {
                    try CloudInitSeed.updateNetwork(at: seedURL, macAddress: address.description)
                }
                try machine.updateConfiguration { $0.networkInterfaces[0].macAddress = address.description }
            } catch {
                // A failed settings write must not leave the setup disc looking for another network card.
                if let seed { try seed.write(to: seedURL, options: .atomic) }
                throw error
            }
        }
        observedAddresses[machine.id] = nil
        lastSeenAddresses[machine.id] = nil
        syncSSHConfiguration()
        syncPortForwards()
    }

    /// Forwards a port on this Mac to a port in `machine`. Takes effect at once if the machine is running.
    func addPortForward(_ forward: PortForward, to machine: VirtualMachine) throws {
        guard forward.hostPort > 0, forward.guestPort > 0 else {
            throw VMError.invalidConfiguration("Ports are numbers from 1 to 65535.")
        }
        guard !machine.configuration.networkInterfaces.isEmpty else {
            throw VMError.invalidConfiguration("“\(machine.name)” has no network interface.")
        }
        for other in library.machines {
            let taken = other.configuration.networkInterfaces.flatMap(\.portForwards)
                .contains { $0.hostPort == forward.hostPort && $0.transport == forward.transport }
            if taken {
                let owner = other.id == machine.id ? "this virtual machine" : "“\(other.name)”"
                throw VMError.invalidConfiguration(
                    "\(forward.transport.rawValue.uppercased()) port \(forward.hostPort) on this Mac already leads to \(owner)."
                )
            }
        }
        try machine.updateConfiguration { $0.networkInterfaces[0].portForwards.append(forward) }
    }

    func removePortForward(_ id: UUID, from machine: VirtualMachine) throws {
        try machine.updateConfiguration { configuration in
            for index in configuration.networkInterfaces.indices {
                configuration.networkInterfaces[index].portForwards.removeAll { $0.id == id }
            }
        }
    }

    /// Opens the forwarded ports of machines that are running and closes those of machines that aren't.
    /// Called whenever something they depend on may have changed, and regularly to retry ports that
    /// couldn't be opened.
    func syncPortForwards() {
        var routes: [UUID: PortRelay.Route] = [:]
        for machine in library.machines where machine.state == .running || machine.state == .paused {
            guard let address = address(for: machine).flatMap(IPv4Address.init) else { continue }
            for forward in machine.configuration.networkInterfaces.flatMap(\.portForwards) {
                routes[forward.id] = PortRelay.Route(
                    transport: forward.transport, hostPort: forward.hostPort,
                    guestAddress: address, guestPort: forward.guestPort,
                    allowsOtherDevices: forward.allowsOtherDevices
                )
            }
        }
        portForwarder.apply(routes)
    }

    private func syncClipboardSharing() {
        for machine in library.machines {
            clipboardSharing.update(machine)
        }
    }

    /// Moves every machine's reserved address along when the default network changes subnet.
    private func remapReservedAddresses(from previous: IPv4Subnet, to current: IPv4Subnet) {
        for machine in library.machines {
            pendingSubnets[machine.id] = (pendingSubnets[machine.id]?.from ?? previous, current)
            do {
                try applyPendingSubnet(to: machine)
            } catch {
                machine.lastError = VMErrorInfo(title: "Couldn't update the address of “\(machine.name)”", message: error.localizedDescription)
            }
        }
        syncSSHConfiguration()
    }

    private func applyPendingSubnet(to machine: VirtualMachine) throws {
        guard pendingSubnets[machine.id] != nil else { return }
        let interfaces = reservedInterfaces(of: machine)
        try machine.updateConfiguration { $0.networkInterfaces = interfaces }
        pendingSubnets[machine.id] = nil
    }

    /// The network takes all its reservations when it starts, including those not yet saved to disk.
    private func reservedInterfaces(of machine: VirtualMachine) -> [NetworkInterfaceConfiguration] {
        var interfaces = machine.configuration.networkInterfaces
        guard let move = pendingSubnets[machine.id] else { return interfaces }
        for index in interfaces.indices {
            guard interfaces[index].usesSharedNetwork, let address = interfaces[index].ipv4Address.flatMap(IPv4Address.init),
                  move.from.contains(address) else { continue }
            interfaces[index].ipv4Address = NetworkManager.remap(address, from: move.from, to: move.to).description
        }
        return interfaces
    }

    /// An unused address on the default network for a new machine.
    func allocateAddress() -> IPv4Address? {
        guard let networkManager else { return nil }
        let used = Set(library.machines.flatMap { machine in
            reservedInterfaces(of: machine).filter(\.usesSharedNetwork).compactMap { $0.ipv4Address.flatMap(IPv4Address.init) }
        })
        // A machine whose disk isn't connected comes back with the address it had.
        let away = library.unavailableMachines.flatMap { $0.ipv4Addresses.compactMap(IPv4Address.init) }
        return networkManager.defaultSubnet.firstAvailableAddress(excluding: used.union(away))
    }

    /// The address the guest is reachable at from the host, if known.
    ///
    /// While a machine runs this is the address it actually holds; otherwise the one reserved for it.
    func address(for machine: VirtualMachine) -> String? {
        if machine.state.isActive, let observed = observedAddresses[machine.id] {
            return observed
        }
        guard let interface = machine.configuration.networkInterfaces.first, interface.usesSharedNetwork else { return nil }
        return interface.ipv4Address
    }

    /// Works out the address each active machine currently holds and updates the SSH hosts if any changed.
    ///
    /// A guest whose agent is connected says so itself. For the others: a guest normally gets its reserved
    /// address. One whose DHCP client doesn't identify itself by MAC address is handed a different one,
    /// which shows up in the lease database. When there is more than one candidate, the one that accepts a
    /// connection on the SSH port wins.
    private func refreshObservedAddresses() async {
        guard let networkManager else { return }
        var updated: [UUID: String] = [:]
        for machine in library.machines where machine.state.isActive {
            guard let interface = machine.configuration.networkInterfaces.first,
                  let macAddress = MACAddress(interface.macAddress)
            else { continue }
            // The LAN's DHCP server owns bridged addresses; the host's lease file and SwiftVM's
            // reservations say nothing about them. Without guest tools the address stays unknown.
            if !interface.usesSharedNetwork {
                if interface.isConnected, machine.agent.isConnected,
                   let address = machine.agent.addresses(ofInterface: interface.macAddress).compactMap(IPv4Address.init).first {
                    updated[machine.id] = address.description
                }
                continue
            }
            if machine.agent.isConnected {
                // A guest with the agent says which address it holds, and nothing has to be worked out.
                // That is the address of the machine's network card, or, where the card is part of a
                // bridge or a bond with a hardware address of its own, whichever address is on the
                // app's network.
                let subnet = networkManager.defaultSubnet
                let onCard = machine.agent.addresses(ofInterface: interface.macAddress).compactMap(IPv4Address.init)
                let reported = onCard.first(where: subnet.contains) ?? onCard.first
                    ?? machine.agent.addresses.compactMap(IPv4Address.init).first(where: subnet.contains)
                if let reported {
                    updated[machine.id] = reported.description
                    lastSeenAddresses[machine.id] = reported.description
                    continue
                }
                // It reports none: its cable is out, it is still asking for an address, or its agent
                // can't tell. Then it is worked out as for any guest, with one difference below.
            }
            let hasAgent = machine.agent.isConnected
            // Where the machine was last known to be for certain, or failing that where it was listed.
            // With an agent on the line the listing was itself only a guess.
            let previous = (lastSeenAddresses[machine.id] ?? (hasAgent ? nil : observedAddresses[machine.id])).flatMap(IPv4Address.init)
            let ssh = machine.configuration.ssh
            var candidates = DHCPLeases.currentAddresses(macAddress: macAddress, hostName: ssh.alias, in: networkManager.defaultSubnet)
            if let reserved = networkManager.activeReservation(for: macAddress), !candidates.contains(reserved) {
                candidates.append(reserved)
            }
            guard var chosen = candidates.first else { continue }
            if candidates.count > 1 {
                var answering: IPv4Address?
                for candidate in candidates where await Reachability.canConnect(to: candidate, port: ssh.port) {
                    answering = candidate
                    break
                }
                // While nothing answers (still starting up), keep what was shown before rather than flip
                // around. A guest whose agent is there and reports no address most likely holds none
                // yet: a lease on the books is then history, and the reserved address is where it will
                // turn up.
                let expected = hasAgent ? networkManager.activeReservation(for: macAddress) : nil
                chosen = answering ?? previous.flatMap { candidates.contains($0) ? $0 : nil } ?? expected ?? chosen
                if let answering {
                    lastSeenAddresses[machine.id] = answering.description
                }
            }
            updated[machine.id] = chosen.description
        }
        if updated != observedAddresses {
            observedAddresses = updated
            syncSSHConfiguration()
        }
        syncPortForwards()
    }

    /// Keeps observed addresses current while machines run. Reading the small lease file is cheap.
    ///
    /// One round runs at a time, every two seconds, and sooner when ``refreshAddressesSoon()`` asks.
    private func startAddressMonitor() {
        Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshObservedAddresses()
                guard let self else { return }
                if isAddressRefreshDue {
                    isAddressRefreshDue = false
                    continue
                }
                let timer = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(2))
                    if !Task.isCancelled {
                        self?.refreshAddressesSoon()
                    }
                }
                await withCheckedContinuation { self.addressMonitorPause = $0 }
                timer.cancel()
            }
        }
    }

    /// Reads what each machine that holds a guest takes of this Mac, every couple of seconds, for the
    /// windows, the menu bar panel and `swiftvm stats` to show. It costs a look at one process per machine.
    private func startUsageMonitor() {
        Task { [weak self] in
            while !Task.isCancelled {
                guard let machines = self?.library.machines else { return }
                for machine in machines where machine.state.isActive || machine.usage != nil {
                    await machine.sampleUsage()
                }
                try? await Task.sleep(for: Self.usageInterval)
            }
        }
    }

    private static let usageInterval: Duration = .seconds(2)

    /// Has the address monitor look again now rather than at its next turn.
    private func refreshAddressesSoon() {
        guard let pause = addressMonitorPause else {
            // A round is under way and may have looked at this machine already.
            isAddressRefreshDue = true
            return
        }
        addressMonitorPause = nil
        pause.resume()
    }

    // MARK: SSH

    /// Rewrites the generated SSH configuration from the current library.
    func syncSSHConfiguration() {
        let entries = library.machines.compactMap { machine -> SSHHostEntry? in
            let configuration = machine.configuration
            guard !configuration.ssh.alias.isEmpty, let address = address(for: machine) else { return nil }
            return SSHHostEntry(
                alias: configuration.ssh.alias,
                hostName: address,
                user: configuration.ssh.user.isEmpty ? nil : configuration.ssh.user,
                port: configuration.ssh.port,
                identityFile: configuration.ssh.identityFile
            )
        }
        do {
            try sshWriter.write(entries)
        } catch {
            generalError = VMErrorInfo(title: "Couldn't update the SSH configuration", message: error.localizedDescription)
        }
    }

    /// Adds or removes the `Include` line in `~/.ssh/config`.
    func setSSHIncludeInstalled(_ installed: Bool) {
        do {
            if installed {
                syncSSHConfiguration()
                try sshWriter.installInclude()
            } else {
                try sshWriter.removeInclude()
            }
        } catch {
            generalError = VMErrorInfo(title: "Couldn't change ~/.ssh/config", message: error.localizedDescription)
        }
        isSSHIncludeInstalled = sshWriter.isIncludeInstalled
    }

    /// The command that opens a shell in the guest, or `nil` if the machine has no SSH alias.
    func sshCommand(for machine: VirtualMachine) -> String? {
        let alias = machine.configuration.ssh.alias
        guard !alias.isEmpty, address(for: machine) != nil else { return nil }
        if isSSHIncludeInstalled {
            return "ssh \(alias)"
        }
        // Without the Include line, point ssh at the generated file explicitly.
        return "ssh -F \(Self.shellQuoted(sshWriter.generatedConfigURL.path)) \(alias)"
    }

    func copySSHCommand(for machine: VirtualMachine) {
        guard let command = sshCommand(for: machine) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
    }

    /// Opens a terminal window connected to the guest.
    func openTerminal(for machine: VirtualMachine) {
        guard let command = sshCommand(for: machine) else { return }
        let alias = machine.configuration.ssh.alias
        if isSSHIncludeInstalled, let url = URL(string: "ssh://\(alias)") {
            // Goes to the user's default terminal app.
            NSWorkspace.shared.open(url)
            return
        }
        runInTerminal(["exec \(command)"], scriptName: "swiftvm-ssh-\(alias)")
    }

    /// The `swiftvm` tool that ships inside the app, if this build has one.
    var commandLineToolURL: URL? {
        let url = Bundle.main.bundleURL.appending(path: "Contents/Helpers/swiftvm")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    /// Opens a terminal window on the guest's serial console, which works without a network and before
    /// the guest has finished starting.
    func openSerialConsole(for machine: VirtualMachine) {
        guard let tool = commandLineToolURL else { return }
        var lines: [String] = []
        // The tool has to look where this copy keeps its data. A copy that was told to keep it elsewhere
        // tells the tool as well; one that wasn't makes sure the shell's own settings don't either.
        if let home = ProcessInfo.processInfo.environment[ControlPaths.homeEnvironmentKey], !home.isEmpty {
            lines.append("export \(ControlPaths.homeEnvironmentKey)=\(Self.shellQuoted(home))")
        } else {
            lines.append("unset \(ControlPaths.homeEnvironmentKey)")
        }
        lines.append("exec \(Self.shellQuoted(tool.path)) console \(machine.id.uuidString)")
        runInTerminal(lines, scriptName: "swiftvm-console-\(machine.id.uuidString.prefix(8))")
    }

    /// Runs shell commands in a new window of the user's terminal app.
    private func runInTerminal(_ lines: [String], scriptName: String) {
        let script = FileManager.default.temporaryDirectory.appending(path: "\(scriptName).command")
        do {
            try (["#!/bin/zsh"] + lines).joined(separator: "\n").appending("\n").write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            NSWorkspace.shared.open(script)
        } catch {
            generalError = VMErrorInfo(title: "Couldn't open Terminal", message: error.localizedDescription)
        }
    }

    private static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Sets the clock of a guest that has just been resumed and thinks it is still the moment it was
    /// suspended. A guest with the agent has it set through the agent, by the machine itself. Without
    /// one, this works for Linux guests that let the host sign in and use `sudo`; others are left to
    /// their own time service.
    private func correctClock(of machine: VirtualMachine) {
        let configuration = machine.configuration
        guard configuration.os.family == .linux else { return }
        let alias = configuration.ssh.alias
        let configURL = sshWriter.generatedConfigURL
        Task {
            // An agent that is there answers at once, and it is known at once when there is none.
            guard await !machine.agent.waitUntilConnected(timeout: .seconds(2)), !alias.isEmpty else { return }
            await Task.detached(priority: .utility) {
                // The guest's network needs a moment to notice it is back.
                for _ in 0..<5 {
                    if (try? GuestClock.setFromHardwareClock(on: alias, configURL: configURL)) != nil { return }
                    try? await Task.sleep(for: .seconds(2))
                }
            }.value
        }
    }

    // MARK: Machines

    /// The SSH aliases that are spoken for: those of the machines, also of the ones being prepared and
    /// the ones whose disk isn't connected, which come back with theirs.
    private func takenAliases(besides machine: VirtualMachine? = nil) -> Set<String> {
        Set(library.machines.filter { $0.id != machine?.id }.map(\.configuration.ssh.alias))
            .union(library.unavailableMachines.compactMap(\.sshAlias))
            .union(reservedAliases)
    }

    /// An SSH alias derived from `name` that no other machine uses.
    func uniqueAlias(for name: String) -> String {
        SSHAlias.unique(SSHAlias.slug(from: name), avoiding: takenAliases())
    }

    /// Keeps an alias for a machine that isn't in the library yet, until its caller releases it.
    func reserveAlias(for name: String) -> String {
        let alias = uniqueAlias(for: name)
        reservedAliases.insert(alias)
        return alias
    }

    /// Gives a machine another SSH name: what `ssh` and `swiftvm` reach it by. Whatever is typed is made
    /// into a name that SSH takes, as a machine's name is when it is created.
    ///
    /// - Returns: The name the machine has now.
    @discardableResult
    func setSSHAlias(_ text: String, for machine: VirtualMachine) throws -> String {
        let alias = SSHAlias.slug(from: text)
        let previous = machine.configuration.ssh.alias
        guard alias != previous else { return previous }
        guard !takenAliases(besides: machine).contains(alias) else {
            throw VMError.invalidConfiguration("Another virtual machine is reached as “\(alias)” already.")
        }
        try machine.updateConfiguration { $0.ssh.alias = alias }
        // A host key is kept under the name. The old name's is of no use any more, and one that an
        // earlier machine left under the new name would turn this machine away.
        for name in [previous, alias] where !name.isEmpty {
            sshWriter.forgetHostKey(for: name)
        }
        return alias
    }

    /// Whether a machine or an in-progress creation already uses `name`. A machine whose disk isn't
    /// connected keeps its name too.
    func isNameTaken(_ name: String) -> Bool {
        let lowered = name.lowercased()
        return library.machines.contains { $0.name.lowercased() == lowered }
            || library.unavailableMachines.contains { $0.name.lowercased() == lowered }
            || creations.contains { $0.name.lowercased() == lowered }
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
    func shutDown(_ machine: VirtualMachine, thenRestart: Bool = false, activatingApp: Bool = false) async -> ShutdownRequest? {
        let request = thenRestart ? await machine.restart() : await machine.shutDown()
        if request == .powerButton, machine.configuration.asksBeforeShuttingDown {
            windows.showMachine(machine.id, activatingApp: activatingApp)
        }
        return request
    }

    /// The user has said how to quit with machines running. From here until the app is gone nothing
    /// starts and the command-line tool is turned down: a machine that came up now, or a snapshot that
    /// began, would be cut off by the quit.
    func closeDown() {
        isClosingDown = true
        library.allowsStarting = false
    }

    /// Shuts down the machines that are up because the app is about to quit, and returns when none is
    /// left running. Call ``closeDown()`` first.
    ///
    /// Running guests with the guest tools are asked through them and shut down properly; they get a
    /// moment for it, and so do guests that were already on their way down. Everything else is stopped
    /// outright: there is no telling how long another guest would take, or whether it would put up a
    /// question that nobody is going to answer.
    func shutDownForQuit(_ machines: [VirtualMachine], patience: Duration = .seconds(45)) async {
        for machine in machines where machine.state == .running && machine.agent.isConnected {
            await machine.shutDown()
        }
        // A macOS guest that was asked with the power button is waiting for an answer on its screen,
        // not shutting down. Its agent, had it one, would have been asked instead.
        func isOnItsWayDown(_ machine: VirtualMachine) -> Bool {
            machine.state == .stopping && (machine.agent.isConnected || !machine.configuration.asksBeforeShuttingDown)
        }
        let deadline = ContinuousClock.now + patience
        while machines.contains(where: isOnItsWayDown), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        for machine in machines where machine.state.isActive {
            await machine.forceStop()
        }
    }

    func delete(_ machine: VirtualMachine) {
        do {
            try remove(machine)
        } catch {
            generalError = VMErrorInfo(title: "Couldn't delete “\(machine.name)”", message: error.localizedDescription)
        }
    }

    /// Deletes each of `machines`. One that can't be deleted, as one that was started in the meantime,
    /// doesn't keep the others from it; what went wrong is said once for all of them.
    func delete(_ machines: [VirtualMachine]) {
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
    private func remove(_ machine: VirtualMachine) throws {
        let alias = machine.configuration.ssh.alias
        try library.remove(machine, movingToTrash: !deletesMachinesPermanently)
        if !alias.isEmpty {
            sshWriter.forgetHostKey(for: alias)
        }
    }

    func revealInFinder(_ machine: VirtualMachine) {
        NSWorkspace.shared.activateFileViewerSelecting([machine.bundle.url])
    }

    var activeMachines: [VirtualMachine] {
        library.machines.filter(\.state.isActive)
    }

    /// Whether a snapshot, a copy, a resize, a move or the saving of a template is under way on any
    /// machine.
    var isWorkingOnMachineFiles: Bool {
        library.machines.contains { $0.activity != nil }
    }

    /// The machines that are on their way to another disk, which unlike the rest of the work on a
    /// machine's files can take a long time.
    var machinesBeingMoved: [VirtualMachine] {
        library.machines.filter { moves[$0.id] != nil }
    }

    /// Returns once no machine's files are being worked on. That work is short, or was called off
    /// if it wasn't, as a move and a template that is being saved are, and stopping the app in the
    /// middle of it could leave a machine half saved.
    func waitForWorkOnMachineFiles() async {
        while isWorkingOnMachineFiles {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Creations that are still working (not failed and waiting to be dismissed).
    var creationsInProgress: [MachineCreation] {
        creations.filter { $0.errorMessage == nil }
    }

    // MARK: Quitting

    /// Quits for the command-line tool, a moment from now so that the tool gets its answer first. Call it
    /// only when no machine is running.
    ///
    /// From here on nothing starts, and further requests from the tool are turned down. That is what
    /// makes it safe to quit without the dialog that asks what to do with running machines: none can
    /// have come up between the check and the quit.
    func quitUnattended() {
        isQuittingUnattended = true
        library.allowsStarting = false
        unattendedQuitTimer = AppDelegate.terminate(after: 0.2)
    }

    /// Goes back to normal after a quit for the command-line tool was called off.
    func cancelUnattendedQuit() {
        isQuittingUnattended = false
        isClosingDown = false
        library.allowsStarting = true
        unattendedQuitTimer?.invalidate()
        unattendedQuitTimer = nil
    }
}
