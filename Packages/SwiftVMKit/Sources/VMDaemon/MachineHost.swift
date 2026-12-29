import AgentControl
import FileSharing
import Foundation
import Installers
import Observation
import QEMUEngine
import SSHIntegration
import SwiftVMProtocol
import VMControl
import VMCore
import VMNetworking
import VZEngine

/// Owns the machine library and the services its machines share.
@MainActor @Observable
public final class MachineHost {
    let libraryOwnership: LibraryOwnership
    @ObservationIgnored var controlServer: ControlServer?
    @ObservationIgnored weak var displayListener: DisplayListener?
    public let library: VMLibrary
    public let settings: HostSettings
    /// The machines that were saved to make new machines from.
    public let templates: VMTemplateLibrary
    /// Downloads Linux images and macOS restore images, into a folder the user can change.
    public internal(set) var downloader: ImageDownloader
    public let sshWriter: SSHConfigWriter
    public let keyManager = SSHKeyManager()
    /// Relays the ports that machines forward from this Mac.
    public let portForwarder = PortForwarder()
    /// Passes copied text and files between this Mac and the guests that share their clipboard.
    let clipboardSharing = ClipboardSharing()
    /// Keeps guest tools installation from overlapping between the menus and command line.
    public let guestToolsInstallation = GuestToolsInstallation()
    /// Hands the USB devices this Mac has given the app to guests.
    public let usb = USBPassthrough()
    /// Serves shared folders to guests on QEMU, which map them as a drive over WebDAV.
    let sharedFolderServer = SharedFolderServer()
    /// Hears from macOS which USB devices those are.
    let usbAccessories = USBAccessoryService()

    /// `nil` if the virtual network couldn't be set up; machines then can't start.
    public private(set) var networkManager: NetworkManager?
    /// Hands each machine to its engine. The library only holds on to it weakly.
    public private(set) var backendProvider: BackendRouter?
    /// Runs Windows guests, with the QEMU inside the app.
    public private(set) var qemuProvider: QEMUBackendProvider?
    /// Where Windows machines that draw with the Mac's GPU replay their Direct3D.
    public let windowsGraphics: WindowsGraphics

    /// A problem that isn't tied to a single machine.
    public var generalError: VMErrorInfo?
    /// What went wrong with a template, which the Templates window shows.
    public var templateProblem: VMErrorInfo?
    /// Whether `~/.ssh/config` includes SwiftVM's generated hosts.
    public internal(set) var isSSHIncludeInstalled = false
    /// Addresses that running machines actually hold, by machine ID.
    var observedAddresses: [UUID: String] = [:]
    /// The address each machine was last known to hold for certain: its agent said so, or it answered
    /// there. It outlives a stop, so that a machine that comes back is first looked for where it was.
    @ObservationIgnored var lastSeenAddresses: [UUID: String] = [:]
    /// The addresses a guest that was resumed can have carried on with, until it is known for certain where
    /// it is. What is observed before that can be a guess.
    @ObservationIgnored var resumedAddresses: [UUID: Set<IPv4Address>] = [:]
    /// Where macOS keeps the addresses it has leased. Tests have a file of their own.
    @ObservationIgnored var leasesURL = DHCPLeases.systemLeasesURL
    /// Machines that have another machine's network address, and get one of their own once they have stopped,
    /// with which of the two they share.
    @ObservationIgnored var machinesToSettle: [UUID: (macAddress: Bool, address: Bool)] = [:]
    /// What the address monitor is waiting on between two rounds. Resuming it starts the next round early.
    @ObservationIgnored var addressMonitorPause: CheckedContinuation<Void, Never>?
    /// Someone asked for another round while one was under way.
    @ObservationIgnored var isAddressRefreshDue = false
    /// Machines that are still being downloaded or prepared.
    public internal(set) var creations: [MachineCreation] = []
    /// A machine being prepared keeps its SSH alias until its task finishes, even if its row is dismissed.
    @ObservationIgnored var reservedAliases: Set<String> = []
    /// The last duplication that was started. Each waits for the one before it, so that two of them can't
    /// pick the same name or SSH alias for their copies.
    @ObservationIgnored var lastDuplication: Task<Void, Never>?
    /// The moves to another folder that are under way, by machine, for calling one off.
    @ObservationIgnored var moves: [UUID: Task<Void, any Error>] = [:]
    /// The disks that are being converted, by machine, for calling one off.
    @ObservationIgnored var conversions: [UUID: Task<Void, any Error>] = [:]
    /// The templates that are being saved, by the machine each is saved from, for calling one off.
    @ObservationIgnored var templateSaves: [UUID: Task<VMTemplate, any Error>] = [:]
    /// macOS machines whose first setup, from the SSH key to letting automation work the desktop, the
    /// app is still carrying out. `swiftvm wait` waits for it, so nothing else works the guest meanwhile.
    @ObservationIgnored var machinesBeingSetUp: Set<UUID> = []
    /// Why a new macOS machine's setup didn't let automation work its desktop, for `swiftvm wait` to say.
    @ObservationIgnored var automationSetupProblems: [UUID: String] = [:]
    /// Machines whose guest is being asked to let the guest tools read its screen right now. The app
    /// uses the guest's mouse and keyboard for that, which two askers would do across each other.
    @ObservationIgnored var machinesBeingAllowed: Set<UUID> = []
    /// Runs GitHub Actions jobs in copies of templates.
    @ObservationIgnored lazy var runners = RunnerService(machines: self, directory: libraryOwnership.directory)
    /// Builds the templates for them.
    @ObservationIgnored lazy var runnerImages = RunnerImages(host: self)
    /// What remembers each machine's desktop between one `swiftvm control` and the next.
    @ObservationIgnored var machineControllers: [UUID: (run: Int, controller: MachineController)] = [:]
    /// Set once the app has agreed to quit for the command-line tool, where there is nobody to ask what
    /// to do with machines. See ``quitUnattended(cancellingCreations:)``.
    @ObservationIgnored var isQuittingUnattended = false
    /// Set once the user has said how to quit with machines running, and those are being suspended or
    /// shut down. See ``closeDown()``.
    @ObservationIgnored var isClosingDown = false
    /// A quit decision may finish while launchd is waiting for the daemon to exit.
    @ObservationIgnored var isStoppingForSignal = false

    let guestAgentProgram: URL?
    let scriptsDirectory: URL

    @ObservationIgnored let appClients = NSHashTable<StateSubscription>.weakObjects()

    public init(
        qemuInstallation: QEMUInstallation?, guestAgentProgram: URL?, ownership: LibraryOwnership? = nil,
        defaultsDomain: String? = AppIdentity.current.bundleIdentifier, sshWriter: SSHConfigWriter? = nil,
        scriptsDirectory: URL = SetupScriptCatalog.userDirectory
    ) throws {
        self.guestAgentProgram = guestAgentProgram
        self.scriptsDirectory = scriptsDirectory
        libraryOwnership = try ownership ?? LibraryOwnership()
        library = VMLibrary(rootDirectory: libraryOwnership.directory)
        templates = VMTemplateLibrary(rootDirectory: libraryOwnership.directory)
        settings = try HostSettings(directory: libraryOwnership.directory, defaultsDomain: defaultsDomain)
        downloader = ImageDownloader(cacheDirectory: settings.downloadsDirectory)
        self.sshWriter = sshWriter ?? SSHConfigWriter(generatedConfigURL: library.rootDirectory.appending(path: "ssh_config"))
        windowsGraphics = WindowsGraphics(
            directory: library.rootDirectory.appending(path: "D3DMetal", directoryHint: .isDirectory), settings: settings
        )
        isSSHIncludeInstalled = self.sshWriter.isIncludeInstalled
        generalError = settings.readError

        do {
            let networkManager = try NetworkManager(rootDirectory: library.rootDirectory)
            networkManager.planProvider = { [weak self] in self?.networkPlan() ?? NetworkPlan() }
            networkManager.willJoin = { [weak self] id, network in
                guard let self, let machine = library.machine(id: id) else { return }
                try checkAddress(of: machine, on: network)
            }
            networkManager.onDefaultSubnetChange = { [weak self] previous, _ in
                self?.remapReservedAddresses(from: previous)
            }
            let graphics = windowsGraphics
            let accessories = usbAccessories
            let qemu = QEMUBackendProvider(
                networkManager: networkManager, installation: qemuInstallation,
                directXHost: { graphics.currentHost() },
                resetUSBDevice: { await accessories.reset($0) }
            )
            let router = BackendRouter(providers: [
                .virtualization: VZBackendProvider(networkManager: networkManager, usbAccessories: usbAccessories),
                .qemu: qemu,
            ])
            router.prepareMachine = { [weak self] machine in
                try self?.checkCard(of: machine)
                try self?.updateReservation(of: machine)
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
        library.onMachinesJoin = { [weak self] machines, listed in
            // Of two that have the same address, the one that was in the library first keeps it. Those that
            // are found in the machines folder come last.
            for machine in machines.reversed() {
                self?.settleNetwork(of: machine, keepingMACAddress: listed.contains(machine.id))
            }
        }
        observeGuestClipboards()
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
        // Those on the Virtualization framework ended with the daemon that ran them. One on QEMU may
        // still run, and is deleted below once it doesn't.
        for machine in library.machines where machine.configuration.engine == .virtualization {
            removeLeftoverRunnerCopy(machine)
        }
        // Nothing is shown of a machine that an app before this one left running on QEMU as it crashed,
        // and its disk would be copied while it writes to it.
        let leftovers = library.machines.filter { $0.configuration.engine == .qemu }
        Task {
            for machine in leftovers where !machine.state.isActive {
                do {
                    try await QEMUBackend.endLeftover(of: machine.configuration, in: machine.bundle)
                    // Its folder can stay claimed for a moment after QEMU is gone.
                    if machine.configuration.isRunnerCopy { try await deleteRunnerCopy(machine.id) }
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
        startAddressMonitor()
        startUsageMonitor()
        startUSBDevices()
    }
}
