import FileSharing
import Foundation
import Installers
import Observation
import QEMUEngine
import SSHIntegration
import VMControl
import VMCore
import VMNetworking
import VZEngine

/// Owns the machine library and the services its machines share.
@MainActor @Observable
public final class MachineHost {
    public let libraryOwnership: LibraryOwnership
    public let library: VMLibrary
    /// The machines that were saved to make new machines from.
    public let templates: VMTemplateLibrary
    /// Downloads Linux images and macOS restore images, into a folder the user can change.
    public internal(set) var downloader: ImageDownloader
    public let sshWriter: SSHConfigWriter
    public let keyManager = SSHKeyManager()
    /// Relays the ports that machines forward from this Mac.
    public let portForwarder = PortForwarder()
    /// Passes copied text between this Mac and the guests that share their clipboard.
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
    /// What the address monitor is waiting on between two rounds. Resuming it starts the next round early.
    @ObservationIgnored var addressMonitorPause: CheckedContinuation<Void, Never>?
    /// Someone asked for another round while one was under way.
    @ObservationIgnored var isAddressRefreshDue = false
    /// A machine being prepared keeps its SSH alias until its task finishes, even if its row is dismissed.
    @ObservationIgnored var reservedAliases: Set<String> = []

    @ObservationIgnored public var onGuestWindowsChange: (@MainActor (VirtualMachine) -> Void)?
    /// A creation keeps its name until it succeeds or is dismissed, even if it failed.
    @ObservationIgnored public var creationNames: @MainActor () -> [String] = { [] }

    public init(qemuInstallation: QEMUInstallation?) throws {
        libraryOwnership = try LibraryOwnership()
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
            networkManager.onDefaultSubnetChange = { [weak self] previous, _ in
                self?.remapReservedAddresses(from: previous)
            }
            let graphics = windowsGraphics
            let qemu = QEMUBackendProvider(
                networkManager: networkManager, installation: qemuInstallation,
                directXHost: { graphics.currentHost() }
            )
            let router = BackendRouter(providers: [
                .virtualization: VZBackendProvider(networkManager: networkManager, usbAccessories: usbAccessories),
                .qemu: qemu,
            ])
            router.prepareMachine = { [weak self] machine in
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
        observeGuestClipboards()
        library.onGuestWindowsChange = { [weak self] machine in self?.onGuestWindowsChange?(machine) }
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
        startAddressMonitor()
        startUsageMonitor()
        startUSBDevices()
    }
}
