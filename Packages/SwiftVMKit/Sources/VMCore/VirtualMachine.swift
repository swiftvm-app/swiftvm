import Foundation
import GuestChannel
import Observation
import SwiftVMProtocol

/// A virtual machine in the library: its bundle, configuration and live state.
@MainActor
@Observable
public final class VirtualMachine: Identifiable {
    public nonisolated let id: UUID
    /// Where the machine is on disk. It only changes when the machine is moved, which it is shut down for.
    public private(set) var bundle: VMBundle
    /// The guest's serial console. It stays the same across restarts.
    public nonisolated let console: SerialConsole
    public private(set) var configuration: VMConfiguration
    public private(set) var state: VMState
    /// The most recent error; cleared when the user dismisses it or the next operation starts.
    public var lastError: VMErrorInfo?
    /// What kept the last start from working, for a caller that acts on the kind of error.
    /// ``lastError`` has it in words.
    @ObservationIgnored public private(set) var startFailure: (any Error)?
    /// Something to tell the user that isn't an error, such as what is left for them to do. Kept apart
    /// from ``lastError`` so that an operation which clears or reports errors leaves it alone.
    public var notice: VMErrorInfo?
    /// Bytes the machine's disks occupy on the host.
    public private(set) var allocatedDiskSize: UInt64 = 0
    /// Points the machine can go back to, oldest first.
    public private(set) var snapshots: [VMSnapshot] = []
    /// Work in progress on the machine's files. Until it is over the machine can't be started or stopped.
    public private(set) var activity: VMActivity?
    /// How far that work has come, from 0 to 1, for work that takes long enough to say.
    public private(set) var activityProgress: Double?
    /// Active drag-and-drop file transfers between this Mac and the guest, keyed by transfer ID.
    private var fileTransfers: [(id: UUID, progress: FileTransferProgress)] = []
    /// The most recent active file transfer, if any.
    public var fileTransfer: FileTransferProgress? { fileTransfers.last?.progress }
    /// The line to the agent in the guest. It is only ever connected while the guest is up and has one.
    public let agent = GuestAgent()
    /// Whether the agent has mounted the shared folders, in a guest that doesn't mount them by itself.
    public private(set) var hasAgentMountedSharedFolders = false
    /// The USB devices of this Mac that the guest has been handed. They are the guest's while it runs: a
    /// machine that stops gives them back, and none is written down.
    public private(set) var usbDevices: [USBDevice] = []
    /// What the machine takes of this Mac's processor and memory, as of the last ``sampleUsage()``.
    /// `nil` while it isn't running, and until it has been read twice.
    public private(set) var usage: ResourceUsage?
    /// How many times the guest has come up since the app was launched, booted or resumed. It tells one
    /// run of the guest from the next, which the state alone doesn't: a restart can be over between two looks.
    @ObservationIgnored public private(set) var startCount = 0
    /// Called when the guest's agent reports addresses, or is gone and reports none any more.
    @ObservationIgnored public var onGuestAddressesChange: (@MainActor (VirtualMachine) -> Void)?
    /// Called when the guest's agent has connected, and when one that was connected is gone.
    @ObservationIgnored public var onGuestAgentChange: (@MainActor (VirtualMachine) -> Void)?
    /// Called with text that was copied in the guest, where its agent shares the clipboard.
    @ObservationIgnored public var onGuestClipboard: (@MainActor (VirtualMachine, String) -> Void)?
    /// Called with the paths of files that were copied in the guest, where its agent shares them.
    @ObservationIgnored public var onGuestClipboardFiles: (@MainActor (VirtualMachine, [String]) -> Void)?
    /// Called when the guest asks for what is on this Mac's clipboard.
    @ObservationIgnored public var onGuestClipboardRequest: (@MainActor (VirtualMachine) -> Void)?
    /// Where the guest's agent finds the shared folders, for a guest that can't have them through a
    /// file-sharing device: a Windows guest, which maps them as a drive over WebDAV. `nil` is the
    /// device's tag, mounted where a Linux guest mounts it.
    @ObservationIgnored public var sharedFoldersPlace: (@MainActor (VirtualMachine) -> SharedFoldersPlace?)?

    /// The account to set up on the first boot after installation. Kept in memory only: if the app quits
    /// before that boot, the guest shows its own setup assistant instead.
    @ObservationIgnored public var pendingProvisioning: GuestProvisioning?

    @ObservationIgnored public weak var backendProvider: (any VMBackendProvider)?
    @ObservationIgnored public var onConfigurationChange: (@MainActor (VirtualMachine) -> Void)?
    /// Called when the guest has been resumed from saved memory, where it believes no time has passed.
    @ObservationIgnored public var onResume: (@MainActor (VirtualMachine) -> Void)?
    /// Called when the guest has come up, booted or resumed. Not when it carries on after a snapshot,
    /// for which it was only away for a moment.
    @ObservationIgnored public var onGuestStart: (@MainActor (VirtualMachine) -> Void)?
    /// How long a guest gets to act on a shutdown request. A guest that is still up after that either
    /// ignored the request or is waiting for someone to confirm it on its screen, so the machine counts as
    /// running again rather than staying stuck in ``VMState/stopping``.
    @ObservationIgnored public var shutdownRequestTimeout: Duration = .seconds(60)
    /// Only a power-button request can leave the guest waiting for an answer on its screen.
    package var shutdownConfirmation: ShutdownConfirmation?
    /// How often a shutdown request is repeated until the guest has acted on it. A request that arrives
    /// while the guest is still starting up is lost, because nothing is listening for the power button
    /// yet. Guests that answer with a question on their screen are only ever asked once.
    @ObservationIgnored public var shutdownRequestRepeatInterval: Duration = .seconds(5)
    /// Whether this Mac's screen is locked. A suspended guest can't be resumed while it is.
    @ObservationIgnored public var isHostLocked: @MainActor () -> Bool = { HostSession.isScreenLocked }
    /// Asked before every start. While it says no, starting does nothing and the machine stays as it is.
    @ObservationIgnored public var isStartAllowed: @MainActor () -> Bool = { true }
    /// The time zone this Mac is in, by its name in the time zone database.
    @ObservationIgnored public var hostTimeZone: @MainActor () -> String = { TimeZone.current.identifier }

    @ObservationIgnored private var backend: (any VMBackend)?
    @ObservationIgnored private var savedState: PackageOwnership.SavedState?
    @ObservationIgnored private var runtimeOwnership: PackageOwnership?
    @ObservationIgnored private var activityOwnership: PackageOwnership?
    @ObservationIgnored private var restartsAfterStop = false
    @ObservationIgnored private var shutdownRequestExpiry: Task<Void, Never>?
    /// The guest has shut down for a restart and its start is about to begin.
    @ObservationIgnored private var isAboutToRestart = false
    /// A pause or resume is under way. Neither has a state of its own.
    @ObservationIgnored private var isChangingPause = false
    /// How many USB devices are being handed to the guest at this moment.
    @ObservationIgnored private var usbDevicesOnTheirWay = 0
    /// The guest's clock may be wrong and has not been set since: it stood still for a while, suspended or
    /// paused, or the guest is Windows and has just started.
    @ObservationIgnored private var isGuestClockStale = false
    /// A Windows guest has said its setup is over, which ``finishWindowsSetup()`` follows up once the
    /// machine has stopped.
    @ObservationIgnored private var finishesWindowsSetupAtStop = false
    /// Counts the times the guest's clock has gone stale, to tell whether it did again while it was being set.
    @ObservationIgnored private var clockStandstills = 0
    /// The run of the guest that ``setupFailureRecordChanges`` counts for.
    @ObservationIgnored private var setupFailureRecordRun: Int?
    /// How often what is on record of the setup scripts' failure has changed in this run of the guest.
    @ObservationIgnored private var setupFailureRecordChanges = 0
    /// A script can fail, be put right and run again, and the next one can fail after it: each of those
    /// is news. A guest that says one thing and then the other without end is heard this often in a
    /// run, and no more.
    private static let maximumSetupFailureRecordChanges = 16
    @ObservationIgnored private var isLookingAfterGuest = false
    /// The counters of the backend's process at the last ``sampleUsage()``, which the next is told from.
    @ObservationIgnored private var lastUsageCounters: ProcessCounters?
    @ObservationIgnored private var isSamplingUsage = false
    @ObservationIgnored private var shouldLookAfterGuestAgain = false

    public init(bundle: VMBundle, configuration: VMConfiguration) {
        self.id = configuration.id
        self.bundle = bundle
        self.console = SerialConsole(logURL: bundle.consoleLogURL)
        self.configuration = configuration
        // Copies left by a revert that was cut short. The files they were meant to replace are intact.
        if !bundle.restoreLeftovers.isEmpty, let ownership = try? PackageOwnership(in: bundle, configuration: configuration) {
            withExtendedLifetime(ownership) { bundle.removeRestoreLeftovers() }
        }
        let memory = PackageOwnership.SavedState(in: bundle)
        self.savedState = memory
        self.state = memory == nil ? .stopped : .suspended
        self.snapshots = bundle.loadSnapshots()
        refreshDiskUsage()
        agent.onConnect = { [weak self] hello in self?.agentDidConnect(hello) }
        agent.onAddressesChange = { [weak self] in
            guard let self else { return }
            onGuestAddressesChange?(self)
        }
        agent.onDisconnect = { [weak self] in
            guard let self else { return }
            // A guest that restarts by itself keeps its machine running, and comes back with nothing mounted.
            hasAgentMountedSharedFolders = false
            canResizeWindowsDisplay = false
            backend?.setLiveDisplayResizing(false)
            backend?.showPointer(nil)
            onGuestAgentChange?(self)
        }
        agent.onClipboard = { [weak self] text in
            guard let self else { return }
            onGuestClipboard?(self, text)
        }
        agent.onClipboardFiles = { [weak self] paths in
            guard let self else { return }
            onGuestClipboardFiles?(self, paths)
        }
        agent.onClipboardRequest = { [weak self] in
            guard let self else { return }
            onGuestClipboardRequest?(self)
        }
        agent.onSetupChange = { [weak self] status in self?.guestSetupDidChange(to: status) }
        agent.onCursor = { [weak self] cursor in self?.backend?.showPointer(cursor) }
    }

    public convenience init(bundle: VMBundle) throws {
        try self.init(bundle: bundle, configuration: bundle.loadConfiguration())
    }

    public var name: String { configuration.name }

    /// What there is to show the user about this machine right now: an error first, then a notice.
    public var message: VMErrorInfo? { lastError ?? notice }

    /// The user has seen ``message``.
    public func dismissMessage() {
        if lastError != nil {
            lastError = nil
        } else {
            notice = nil
        }
    }

    /// Whether the guest has shut down, or is about to, in order to be started again right away.
    public var isRestartPending: Bool { restartsAfterStop || isAboutToRestart }

    /// Whether a viewer can attach to this run.
    public var hasDisplay: Bool { backend != nil }

    /// Only the authenticated app display may use the guest's keyboard and screen while
    /// automation is disabled or locked. A guest can ask for input while shutting down.
    package var displayBackend: (any VMBackend)? {
        state.isActive ? backend : nil
    }

    /// Whether the guest takes a new display size only as it starts. Older Windows 3D drivers don't
    /// add modes while running; until the guest confirms support, keep the pixel-for-pixel boot size.
    public var startsAtDisplaySize: Bool {
        configuration.engine == .qemu && configuration.os.family == .windows
            && configuration.display.adapter == .virtioGPU3D && configuration.display.automaticallyResizes
            && !canResizeWindowsDisplay
    }

    /// Confirmed by the connected guest, not by the driver files bundled with the app.
    private var canResizeWindowsDisplay = false

    /// The size the machine's window would show the guest's display at pixel for pixel, for a guest that
    /// ``startsAtDisplaySize``. `nil` until the window has said, and while the machine isn't running.
    public private(set) var wantedDisplaySize: DisplayPixels?
    /// The size of the guest's display now. `nil` until the engine has said, and while the machine
    /// isn't running.
    public private(set) var displaySize: DisplayPixels?
    /// The size the guest's display started at in this run. A new size in the configuration is the
    /// next run's.
    @ObservationIgnored private var startingDisplaySize = DisplayPixels(width: 0, height: 0, scale: 1)

    /// Whether the guest's display has come to the size it starts at. On its way there it shows the
    /// firmware's sizes.
    public var hasStartingDisplaySize: Bool {
        guard let displaySize else { return false }
        return displaySize.width == startingDisplaySize.width && displaySize.height == startingDisplaySize.height
    }

    /// Whether the window shows the guest's display pixel for pixel. Only a guest that
    /// ``startsAtDisplaySize`` can be shown otherwise, after its window changed size.
    public var isDisplaySharp: Bool {
        guard startsAtDisplaySize, hasStartingDisplaySize, let wantedDisplaySize, let displaySize else { return true }
        return wantedDisplaySize.width == displaySize.width && wantedDisplaySize.height == displaySize.height
    }


    /// Has the guest start at the size its window shows it at pixel for pixel, from its next start on.
    /// The caller restarts it.
    public func startAtWantedDisplaySize() throws {
        guard let wantedDisplaySize else { return }
        try updateConfiguration { configuration in
            configuration.display.widthInPixels = wantedDisplaySize.width
            configuration.display.heightInPixels = wantedDisplaySize.height
            configuration.display.pixelsPerInch = Int((wantedDisplaySize.scale * 72).rounded())
        }
    }

    /// Whether the guest's windows can be shown one by one on the Mac, each in a window of its own:
    /// a Windows guest on QEMU whose agent reports them.
    public var canShowGuestWindows: Bool {
        state == .running && configuration.engine == .qemu && configuration.os.family == .windows
            && agent.offers(GuestFeature.seamless)
    }

    /// Asks the guest's display to be this many pixels, at `scale` pixels to a point, as the machine's
    /// window does when it changes size.
    public func requestDisplaySize(width: Int, height: Int, scale: Double) {
        backend?.requestDisplaySize(width: width, height: height, scale: scale)
    }

    /// Presses keys of the machine's own keyboard, for someone at this Mac: the Windows key that opens
    /// the Start menu. Not something the command line asks for: it goes by no setting for automation.
    public func pressKeys(_ keys: GuestJob.Keys) async throws {
        guard state == .running, let backend else { throw VMError.notRunning(name: name) }
        try await backend.keys(keys)
    }

    public var canSuspend: Bool {
        (state == .running || state == .paused) && backend?.canSaveState == true
    }

    // MARK: Configuration

    /// Mutates and persists the configuration. Changes that can apply to a running guest are applied live.
    public func updateConfiguration(_ body: (inout VMConfiguration) -> Void) throws {
        var updated = configuration
        body(&updated)
        guard updated != configuration else { return }
        let ownership = try claimPackage()
        defer { withExtendedLifetime(ownership) {} }
        // A running or suspended guest still has its old attachment and MAC address. Keep address
        // discovery and forwarded ports with that card until it has shut down and can change them together.
        if state != .stopped, updated.networkInterfaces.contains(where: { interface in
            let previous = configuration.networkInterfaces.first(where: { $0.id == interface.id })
            return previous?.bridgedInterfaceIdentifier != interface.bridgedInterfaceIdentifier
                || previous?.macAddress != interface.macAddress
        }) {
            throw VMError.invalidConfiguration("Shut down the virtual machine before changing its network.")
        }
        if let activity, updated.networkInterfaces.contains(where: { interface in
            configuration.networkInterfaces.first(where: { $0.id == interface.id })?.macAddress != interface.macAddress
        }) {
            throw VMError.busy(name: name, activity)
        }
        try bundle.save(updated)
        let previous = configuration
        configuration = updated

        if let backend, state == .running || state == .paused {
            if previous.sharedFolders != updated.sharedFolders {
                try backend.setSharedFolders(updated.sharedFolders)
                // QEMU gives each folder of a Linux guest a device, and adds none while it runs.
                if updated.engine == .qemu, updated.os.family == .linux {
                    notice = VMErrorInfo(
                        title: "“\(updated.name)” sees the change to its shared folders the next time it starts",
                        message: "A machine with graphics acceleration gets its shared folders when it starts. Restart it to use them."
                    )
                }
            }
            for (index, interface) in updated.networkInterfaces.enumerated() {
                let before = previous.networkInterfaces.first { $0.id == interface.id }
                if let before, before.isConnected != interface.isConnected {
                    do {
                        try backend.setNetworkInterface(interface.id, connected: interface.isConnected)
                    } catch {
                        // A bridge adapter may have disappeared. Leave the cable as it was so that
                        // plugging it in again retries the attachment instead of becoming a no-op.
                        configuration.networkInterfaces[index].isConnected = before.isConnected
                        try bundle.save(configuration)
                        onConfigurationChange?(self)
                        throw error
                    }
                }
            }
        }
        onConfigurationChange?(self)
    }

    // MARK: Removable drives

    /// Plugs a disc or disk image in as a USB drive: right away if the guest is running, otherwise from
    /// the next start.
    public func attachImage(_ image: RemovableImage) async throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: image.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw VMError.invalidConfiguration("“\(image.path)” isn't a disc or disk image.")
        }
        guard !configuration.removableImages.contains(where: { $0.path == image.path }) else {
            throw VMError.invalidConfiguration("“\(image.name)” is already attached to “\(name)”.")
        }
        if let backend = try backendForDriveChange() {
            try await backend.attachRemovableImage(image)
        }
        try updateConfiguration { $0.removableImages.append(image) }
    }

    /// Unplugs a drive, like pulling a USB stick: a guest that is still writing to it loses that data.
    public func ejectImage(_ id: UUID) async throws {
        guard configuration.removableImages.contains(where: { $0.id == id }) else { return }
        if let backend = try backendForDriveChange() {
            try await backend.detachRemovableImage(id)
        }
        try updateConfiguration { $0.removableImages.removeAll { $0.id == id } }
    }

    /// The backend to tell about a drive being plugged in or pulled, `nil` if the machine is shut down.
    /// Throws while drives can't change at all.
    private func backendForDriveChange() throws -> (any VMBackend)? {
        if let activity {
            throw VMError.busy(name: name, activity)
        }
        switch state {
        case .stopped:
            return nil
        case .running, .paused:
            return backend
        case .suspended:
            // The saved memory expects the drives it was saved with.
            throw VMError.invalidConfiguration("“\(name)” is suspended. Resume it to change its drives.")
        case .starting, .restoring, .suspending, .stopping:
            throw VMError.invalidConfiguration("“\(name)” is busy starting up or shutting down. Try again in a moment.")
        }
    }

    // MARK: USB devices

    /// Hands a USB device of this Mac to the running guest. The Mac is without it until it is detached
    /// or pulled out, or the machine stops.
    public func attachUSBDevice(_ device: USBDevice) async throws {
        if let activity {
            throw VMError.busy(name: name, activity)
        }
        guard state != .paused else {
            throw VMError.invalidConfiguration("“\(name)” is paused. Resume it to attach a USB device.")
        }
        guard state == .running, let backend else { throw VMError.notRunning(name: name) }
        guard !usbDevices.contains(where: { $0.id == device.id }) else { return }
        usbDevicesOnTheirWay += 1
        defer { usbDevicesOnTheirWay -= 1 }
        try await backend.attachUSBDevice(device)
        guard isCurrent(backend) else {
            // The guest stopped while the device was on its way, and its machine gave it back.
            throw VMError.notRunning(name: name)
        }
        usbDevices.append(device)
    }

    /// Gives a USB device back to this Mac, like pulling it out of the guest: a guest that is still
    /// writing to it loses that data.
    public func detachUSBDevice(_ id: USBDevice.ID) async throws {
        guard usbDevices.contains(where: { $0.id == id }), let backend else { return }
        try await backend.detachUSBDevice(id)
        usbDevices.removeAll { $0.id == id }
    }

    /// A USB device that the guest had is gone from this Mac. The engine says so itself when a device is
    /// pulled out; this is for the host's word, which may come first or be the only one.
    public func usbDeviceDidDisappear(_ id: USBDevice.ID) {
        guard usbDevices.contains(where: { $0.id == id }) else { return }
        usbDevices.removeAll { $0.id == id }
        if let backend {
            // What the engine still holds of it is of no use to the guest.
            Task { try? await backend.detachUSBDevice(id) }
        }
    }

    // MARK: Guest agent

    /// Starts looking for the agent in a guest that has just come up.
    private func reachForAgent() {
        agent.start { [weak self] in
            guard let self else { throw CancellationError() }
            return try await connectToGuest(port: GuestProtocol.agentPort)
        }
    }

    /// The size the window last asked the guest's display for, for an agent that fits its desktop to it.
    private var requestedDisplaySize: (width: Int, height: Int, scale: Double)?

    private func agentDidConnect(_ hello: AgentHello) {
        let windowsDisplay = configuration.engine == .qemu && configuration.os.family == .windows
        canResizeWindowsDisplay = windowsDisplay && configuration.display.adapter == .virtioGPU3D
            && hello.features.contains(GuestFeature.liveDisplayResize)
        backend?.setLiveDisplayResizing(canResizeWindowsDisplay)
        // The Mac draws the pointer a guest's own display driver can't move at the Mac's speed.
        agent.handOverPointer(hello.features.contains(GuestFeature.nativePointer))
        if startsAtDisplaySize || windowsDisplay && !configuration.display.automaticallyResizes {
            // A fixed display still needs its mode and DPI applied: no window resize will ask for it.
            let size = startingDisplaySize
            if !startsAtDisplaySize && (configuration.display.adapter != .virtioGPU3D || canResizeWindowsDisplay) {
                backend?.requestDisplaySize(width: size.width, height: size.height, scale: size.scale)
            }
            agent.sendDisplaySize(width: size.width, height: size.height, scale: size.scale)
        } else if canResizeWindowsDisplay {
            // Also notify the device: 5K modes need the driver's custom-mode path, not just EDID.
            let size = requestedDisplaySize.map { DisplayPixels(width: $0.width, height: $0.height, scale: $0.scale) }
                ?? wantedDisplaySize ?? startingDisplaySize
            backend?.requestDisplaySize(width: size.width, height: size.height, scale: size.scale)
            agent.sendDisplaySize(width: size.width, height: size.height, scale: size.scale)
        } else if let size = requestedDisplaySize {
            agent.sendDisplaySize(width: size.width, height: size.height, scale: size.scale)
        }
        // The guest knows best what it is. One that was upgraded says so here, and one that was installed
        // from a disc says it for the first time.
        if let name = hello.system.displayName {
            try? updateConfiguration { configuration in
                configuration.os.productName = name
                if configuration.os.family == .linux, let distribution = hello.system.id, !distribution.isEmpty {
                    configuration.os.distribution = distribution
                }
                if let build = hello.system.build, !build.isEmpty {
                    configuration.os.build = build
                }
            }
        }
        // A driver for a display that follows the window is used from the guest's next start: the
        // hardware of a machine that runs doesn't change.
        if hello.features.contains(GuestFeature.resizableDisplay), !configuration.installation.hasDisplayDriver {
            try? updateConfiguration { $0.installation.hasDisplayDriver = true }
        }
        if hello.features.contains(GuestFeature.acceleratedDisplay), !configuration.installation.hasAcceleratedDisplayDriver {
            try? updateConfiguration { $0.installation.hasAcceleratedDisplayDriver = true }
        }
        onGuestAgentChange?(self)
        Task { await lookAfterGuest() }
    }

    /// What the guest's setup script is called while it is still to run or running, and `nil` once it
    /// is over: `Setting up KDE Plasma`.
    public var setupTitle: String? {
        guard state == .running, let setup = agent.setup, setup.isUnderWay else { return nil }
        return setup.title
    }

    /// What that script is busy with: the step it says it is at, or failing that what it is called.
    public var setupActivity: String? {
        guard let setupTitle else { return nil }
        return agent.setup?.step ?? setupTitle
    }

    /// The guest's setup scripts have got somewhere. That one failed is news once, also when it failed
    /// while the app wasn't looking: what the user has been told is written down, so that a guest
    /// that comes back up with a script that failed long ago has nothing new to tell. Run again, it is
    /// at work again, and a failure after that is news once more.
    private func guestSetupDidChange(to status: GuestSetupStatus) {
        if status.state == .finished, configuration.os.family == .windows, configuration.installation.attachesSeedImage {
            finishesWindowsSetupAtStop = true
        }
        let hasFailed = status.state == .failed
        guard hasFailed != configuration.installation.hasReportedSetupFailure else { return }
        if setupFailureRecordRun != startCount {
            setupFailureRecordRun = startCount
            setupFailureRecordChanges = 0
        }
        guard setupFailureRecordChanges < Self.maximumSetupFailureRecordChanges else { return }
        setupFailureRecordChanges += 1
        if hasFailed {
            let place = status.step.map { " at “\($0)”" } ?? ""
            notice = VMErrorInfo(
                title: status.name.map { "\($0) couldn't be set up in “\(name)”" } ?? "The setup script failed in “\(name)”",
                message: "The setup script stopped with an error\(place). What it printed is in \(GuestIntegration.setupLogPath) in the virtual machine. To run it again, run this there:\n\n\(GuestIntegration.setupRetryCommand)",
                copyableText: GuestIntegration.setupRetryCommand
            )
        }
        try? updateConfiguration { $0.installation.hasReportedSetupFailure = hasFailed }
    }

    /// A Windows guest has set itself up. Its installer and drivers come out, and so does its setup disc,
    /// which holds the account's password. The guest restarts at the end of its setup, and the machine
    /// comes back without them. Not before it stops: until then QEMU has them plugged in, and memory saved
    /// in between expects them back.
    private func finishWindowsSetup() {
        try? updateConfiguration { configuration in
            let media = Set(configuration.installation.setupMedia)
            configuration.removableImages.removeAll { media.contains($0.id) }
            configuration.installation.setupMedia = []
            configuration.installation.attachesSeedImage = false
            configuration.installation.isProvisioned = true
        }
        bundle.removeSeedImage()
    }

    /// Where the agent mounts the folders a guest has through its file-sharing device.
    private static let deviceSharedFoldersPlace = SharedFoldersPlace(tag: GuestIntegration.sharedFoldersTag, mountPoint: GuestIntegration.sharedFoldersMountPoint)

    /// Where the guest finds its shared folders on a device of the machine's own: the one device of
    /// Apple's virtualization, or on QEMU a Linux guest's device for each folder it started with. A
    /// Windows guest on QEMU has none: the app serves its folders (``sharedFoldersPlace``).
    private var ownSharedFoldersPlace: SharedFoldersPlace? {
        switch (configuration.engine, configuration.os.family) {
        case (.virtualization, _):
            return Self.deviceSharedFoldersPlace
        case (.qemu, .linux):
            let folders = GuestIntegration.folderDevices(of: configuration.sharedFolders)
            guard !folders.isEmpty else { return nil }
            return SharedFoldersPlace(tag: GuestIntegration.sharedFoldersTag, mountPoint: GuestIntegration.sharedFoldersMountPoint, folders: folders)
        case (.qemu, _):
            return nil
        }
    }

    /// Does through the agent what the guest needs from the host right now: a clock that is right, its
    /// shared folders mounted, and once in its life this Mac's time zone. Called when the agent connects
    /// and whenever one of them may be due.
    private func lookAfterGuest() async {
        // One round at a time. Whoever comes while one is under way has it run once more instead, so
        // that nothing is asked of the agent twice.
        guard !isLookingAfterGuest else {
            shouldLookAfterGuestAgain = true
            return
        }
        isLookingAfterGuest = true
        defer { isLookingAfterGuest = false }
        repeat {
            shouldLookAfterGuestAgain = false
            let run = startCount
            let standstills = clockStandstills
            // First the clock: until it is right, everything in the guest that goes by the time is off.
            // A guest that was paused again while the time was on its way has it set once more.
            if isGuestClockStale, await agent.setClock(), run == startCount, standstills == clockStandstills {
                isGuestClockStale = false
            }
            // Looked up only when there is something to mount. A machine on QEMU has its folders where
            // the app serves them, and none while it can't.
            if !configuration.mountsSharedFoldersAutomatically, !hasAgentMountedSharedFolders,
               let place = sharedFoldersPlace?(self) ?? ownSharedFoldersPlace,
               await agent.mountSharedFolders(tag: place.tag, at: place.mountPoint, folders: place.folders),
               // The answer may come after the guest has stopped, or stopped and started again.
               run == startCount, agent.isConnected {
                hasAgentMountedSharedFolders = true
            }
            // A guest that set itself up was never asked where it is. One that can be told is told once;
            // whoever picks another time zone in the guest afterwards keeps it.
            if agent.setsTimeZone, !configuration.installation.hasHostTimeZone,
               await agent.setTimeZone(hostTimeZone()), run == startCount {
                try? updateConfiguration { $0.installation.hasHostTimeZone = true }
            }
        } while shouldLookAfterGuestAgain
    }

    // MARK: Guest socket

    /// Connects to a port in the running guest over its socket device, which needs no network in the
    /// guest. The connection is closed when the returned handle is released.
    public func connectToGuest(port: UInt32) async throws -> FileHandle {
        guard state == .running, let backend else { throw VMError.notRunning(name: name) }
        return try await backend.connectToGuest(port: port)
    }

    /// Has the guest's agent take on `job`, and returns the connection that carries the job from there:
    /// ``JobFrame``s both ways, until the agent ends it or the connection is closed, which calls it off.
    ///
    /// Nothing is asked of a guest whose machine isn't to be driven from the command line, and nothing
    /// of an agent that doesn't say it does this kind of job.
    public func openJob(_ job: GuestJob, answerTimeout: TimeInterval = 15) async throws -> FileHandle {
        guard configuration.automation.isAllowed else { throw GuestJobError.notAllowed(name: name) }
        guard state == .running, let backend else { throw VMError.notRunning(name: name) }
        guard agent.isConnected else { throw GuestJobError.noAgent(name: name) }
        // The guest refuses for itself. Asking it would only take longer to say so.
        guard !agent.isLocked else { throw GuestJobError.locked(name: name) }
        guard let feature = job.feature, agent.offers(feature) else {
            // The agent's version is the guest's word. What is shown of it is short and plain.
            let version = agent.version.map { ShownText.line($0, limit: 32) }
            throw GuestJobError.notOffered(name: name, version: version)
        }
        // A job is one line, and an agent passes over a line that is longer than lines may be.
        guard GuestMessageCoding.line(for: job).count < GuestProtocol.maximumLineLength else { throw GuestJobError.tooLong }
        let connection: FileHandle
        do {
            connection = try await backend.connectToGuest(port: GuestProtocol.jobPort)
        } catch {
            throw GuestJobError.noAnswer(name: name)
        }
        // Waiting for the agent's answer holds a thread of its own: not the main actor, and none of
        // the few that everything else that waits here shares.
        let descriptor = connection.fileDescriptor
        let answer = await withCheckedContinuation { (continuation: CheckedContinuation<GuestJobAnswer?, Never>) in
            Thread.detachNewThread {
                continuation.resume(returning: GuestJobLine.open(job, over: descriptor, timeout: answerTimeout))
            }
        }
        guard let answer else { throw GuestJobError.noAnswer(name: name) }
        guard answer.ok else {
            // The guest's own words, made fit to show on this Mac.
            let reason = answer.error.map { ShownText.line($0, limit: GuestJobError.longestReason) } ?? ""
            throw GuestJobError.refused(reason.isEmpty ? "The guest tools in “\(name)” refused, without saying why." : reason)
        }
        return connection
    }

    /// Has the guest's agent do `job` to its end, and returns what it put out. Commands receive `input`
    /// before end of input. For short jobs: one that doesn't finish within `patience` is called off.
    public func collect(_ job: GuestJob, input: Data? = nil, patience: TimeInterval = 30) async throws -> Data {
        let connection = try await openJob(job)
        let descriptor = connection.fileDescriptor
        let name = name
        let outcome: Result<Data, GuestJobError> = await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                let writer = DispatchGroup()
                if job.takesInput {
                    _ = fcntl(descriptor, F_SETNOSIGPIPE, 1)
                    writer.enter()
                    Thread.detachNewThread {
                        defer { writer.leave() }
                        if let input, !input.isEmpty, !JobFrame.write(.input, input, to: descriptor) { return }
                        JobFrame.write(.input, to: descriptor)
                    }
                }
                let deadline = Date().addingTimeInterval(patience)
                let result: Result<Data, GuestJobError> = {
                    var collected = Data()
                    var errors = Data()
                    while true {
                        guard let frame = try? JobFrame.read(from: descriptor, timeout: deadline.timeIntervalSinceNow) else {
                            return .failure(.noAnswer(name: name))
                        }
                        switch frame.kind {
                        case .output:
                            guard collected.count + frame.payload.count <= Self.longestCollectedOutput else {
                                return .failure(.tooLong)
                            }
                            collected.append(frame.payload)
                        case .errorOutput:
                            errors.append(frame.payload.prefix(max(0, 2000 - errors.count)))
                        case .end:
                            let end = frame.end ?? .success
                            if let error = end.shownError {
                                return .failure(.refused(error))
                            } else if end.status != 0 {
                                let reason = ShownText.line(String(decoding: errors, as: UTF8.self), limit: GuestJobError.longestReason)
                                return .failure(.refused(reason.isEmpty ? "The guest tools in “\(name)” gave up, without saying why." : reason))
                            } else {
                                return .success(collected)
                            }
                        case .input:
                            break
                        }
                    }
                }()
                // Read while sending: a command can fill its output pipe before consuming its input.
                // Wake a stalled writer, and wait before the descriptor's number can be reused.
                shutdown(descriptor, SHUT_RDWR)
                writer.wait()
                continuation.resume(returning: result)
            }
        }
        // Hanging up is what ends the job on the agent's side.
        try? connection.close()
        return try outcome.get()
    }

    /// The most that a job which is collected may put out: the tree of a screen is the longest.
    private nonisolated static let longestCollectedOutput = 64 << 20

    // MARK: The machine's own display, mouse and keyboard

    /// What the machine's display shows right now. Like a job, only for a machine that is to be driven
    /// from the command line.
    public func frame() async throws -> ScreenFrame {
        try await drivableBackend().frame()
    }

    /// Uses the machine's own mouse, on any guest, at a login screen too, with nothing in it to allow it.
    public func pointer(_ request: GuestPointer) async throws {
        let backend = try drivableBackend()
        let turnsWheel = request.action == .scroll ? await guestTurnsWheel() : false
        try await backend.pointer(request, guestTurnsWheel: turnsWheel)
    }

    /// Presses keys of the machine's own keyboard, or has the guest's agent type text that keyboard
    /// has no keys for.
    public func press(_ keys: GuestJob.Keys) async throws {
        let backend = try drivableBackend()
        let needsAgent = (keys.text ?? "").contains { MacKeys.press(typing: $0) == nil }
        if needsAgent, agent.offers(GuestFeature.input) {
            _ = try await collect(.keys(.init(text: keys.text)), patience: 60)
            if let presses = keys.keys {
                try await backend.keys(.init(keys: presses))
            }
            return
        }
        try await backend.keys(keys)
    }

    private func drivableBackend() throws -> any VMBackend {
        guard configuration.automation.isAllowed else { throw GuestJobError.notAllowed(name: name) }
        // The display, mouse and keyboard are this Mac's to use, and the guest has no say over them: only
        // this keeps a locked guest from being driven from the command line.
        guard !agent.isLocked else { throw GuestJobError.locked(name: name) }
        guard state == .running, let backend else { throw VMError.notRunning(name: name) }
        return backend
    }

    // MARK: Locking

    /// Locks the guest against this Mac: its guest tools take no jobs, and SSH asks for a password.
    public func lock() async throws {
        try lockingAgent()
        try check(await agent.lock())
    }

    /// Unlocks the guest with the password of its own account, its SSH user, or without one of whoever is
    /// logged in at its screen. The guest checks the password, and that the account administers it.
    public func unlock(password: String) async throws {
        try lockingAgent()
        let user = configuration.ssh.user
        try check(await agent.unlock(user: user.isEmpty ? nil : user, password: password))
    }

    private func lockingAgent() throws {
        guard state == .running else { throw VMError.notRunning(name: name) }
        guard agent.isConnected else { throw GuestJobError.noAgent(name: name) }
        guard agent.offers(GuestFeature.lock) else {
            throw GuestJobError.notOffered(name: name, version: agent.version.map { ShownText.line($0, limit: 32) })
        }
    }

    private func check(_ result: GuestRequestResult?) throws {
        guard let result else { throw GuestJobError.noAnswer(name: name) }
        guard result.ok else {
            let reason = result.error.map { ShownText.line($0, limit: GuestJobError.longestReason) } ?? ""
            throw GuestJobError.refused(reason.isEmpty ? "The guest tools in “\(name)” refused, without saying why." : reason)
        }
    }

    /// Whether the guest scrolls the other way round than its wheel is turned. macOS does, until
    /// someone turns that off in its settings, which only the guest can tell: its agent is asked, and
    /// a guest without one is taken to be as macOS comes.
    private func guestTurnsWheel() async -> Bool {
        // Only macOS turns its wheel around by default.
        guard configuration.os.family == .macOS else { return false }
        guard agent.isConnected, agent.offers(GuestFeature.exec) else { return true }
        // Asked of the guest once per start: nobody changes it between two scrolls, and it takes a process.
        if let known = knownWheelDirection, known.run == startCount { return known.turns }
        let setting = GuestJob.exec(.init(arguments: ["/usr/bin/defaults", "read", "-g", "com.apple.swipescrolldirection"]))
        guard let said = try? await collect(setting, patience: 5) else { return true }
        let turns = String(decoding: said, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) != "0"
        knownWheelDirection = (startCount, turns)
        return turns
    }

    @ObservationIgnored private var knownWheelDirection: (run: Int, turns: Bool)?

    /// Reads what the machine takes of this Mac now, into ``usage``. Called at regular intervals: the
    /// processor's share is that of the time since the last call.
    public func sampleUsage() async {
        guard state.isActive, let backend else {
            clearUsage()
            return
        }
        guard !isSamplingUsage else { return }
        isSamplingUsage = true
        defer { isSamplingUsage = false }
        guard let pid = await backend.hostProcessID(), isCurrent(backend),
              let counters = ProcessCounters.read(pid: pid)
        else {
            if isCurrent(backend) { clearUsage() }
            return
        }
        let earlier = lastUsageCounters
        lastUsageCounters = counters
        let reading = earlier.flatMap { ResourceUsage(from: $0, to: counters) }
        if reading != usage {
            usage = reading
        }
    }

    private func clearUsage() {
        lastUsageCounters = nil
        if usage != nil {
            usage = nil
        }
    }

    public func refreshDiskUsage() {
        allocatedDiskSize = bundle.allocatedSize(of: configuration.disks.filter { !$0.readOnly })
    }

    /// The machine's bundle is somewhere else on disk from now on: it was moved there. The machine is
    /// shut down, so nothing of it is open in the old place.
    func relocate(to bundle: VMBundle) {
        self.bundle = bundle
        console.setLogURL(bundle.consoleLogURL)
        refreshDiskUsage()
    }

    /// Says how far `activity` has come. Word that arrives after the work is over is dropped.
    public func reportProgress(_ fraction: Double, of activity: VMActivity) {
        guard self.activity == activity else { return }
        activityProgress = fraction
    }

    // MARK: Lifecycle

    /// Boots the machine, or restores it if it was suspended.
    ///
    /// - Parameter inRecovery: Boot a stopped macOS guest into its recovery environment.
    public func start(inRecovery: Bool = false) async {
        guard activity == nil, !isAboutToRestart else { return }
        await performStart(inRecovery: inRecovery)
    }

    /// - Parameter carryingOn: The guest goes back to what it was doing a moment ago, after a snapshot.
    private func performStart(inRecovery: Bool = false, carryingOn: Bool = false, retaining claim: PackageOwnership? = nil) async {
        guard state == .stopped || state == .suspended, isStartAllowed() else { return }
        let restoring = state == .suspended
        startFailure = nil
        let ownership: PackageOwnership
        do {
            if let claim {
                // Recovery after a failed snapshot must not bypass a failed release check.
                try claim.requireMatches(bundle)
                try claim.requireConfiguration(configuration, in: bundle)
                try claim.requireReleasedResources(for: configuration)
                try claim.requireSavedState(savedState, in: bundle)
                ownership = claim
            } else {
                ownership = try claimPackage()
            }
            if restoring, configuration.os.family != .macOS {
                try ownership.requireRuntimeResource(bundle.efiVariableStoreURL.lastPathComponent)
            }
        } catch {
            startFailure = error
            // Contention or a stale view says nothing about whether saved memory can be resumed.
            report(error, title: "Couldn't start “\(name)”")
            return
        }
        lastError = nil
        state = restoring ? .restoring : .starting
        runtimeOwnership = ownership
        do {
            guard let backendProvider else { throw VMError.noBackendProvider }
            let backend = try await backendProvider.makeBackend(for: self, console: console.connect(continuing: restoring), ownership: ownership.forBackend())
            backend.eventHandler = { [weak self] event in self?.handle(event) }
            self.backend = backend
            let display = configuration.display
            startingDisplaySize = DisplayPixels(
                width: display.widthInPixels, height: display.heightInPixels, scale: Double(display.pixelsPerInch) / 72
            )

            var options = VMStartOptions()
            if restoring {
                options.savedState = bundle.savedStateURL
            } else if inRecovery {
                options.startsInRecovery = true
            } else if !configuration.installation.isProvisioned {
                options.provisioning = pendingProvisioning
            }
            // Construction can suspend. Never boot over unrecognized memory or resume a missing image.
            try ownership.requireMatches(bundle)
            try ownership.requireSavedState(savedState, in: bundle)
            try await backend.start(options: options)
            // The guest can be gone again by the time the start is reported, for instance stopped with
            // an error. Then everything has been cleaned up already.
            guard isCurrent(backend) else { return }
            if restoring {
                bundle.removeSavedState()
                savedState = nil
            }
            if options.provisioning != nil {
                // The guest only reads the account on this boot; a later start must not offer it again.
                pendingProvisioning = nil
                try? updateConfiguration { $0.installation.isProvisioned = true }
            }
            state = .running
            startCount += 1
            // Windows takes its hardware clock for local time, and QEMU starts that in this Mac's. A guest
            // in another time zone is hours off until its clock is set.
            isGuestClockStale = restoring || configuration.os.family == .windows
            clockStandstills += 1
            reachForAgent()
            if restoring {
                onResume?(self)
            }
            if !carryingOn {
                onGuestStart?(self)
            }
        } catch {
            startFailure = error
            tearDownBackend()
            console.disconnect()
            state = restoring ? .suspended : .stopped
            if restoring, isHostLocked() {
                // The saved memory is fine; it just can't be read back right now.
                lastError = VMErrorInfo(
                    title: "Couldn't resume “\(name)”",
                    message: "This Mac is locked, and a suspended virtual machine can only be resumed while it is unlocked. Unlock the Mac and resume “\(name)” again. (\(error.localizedDescription))"
                )
            } else if restoring {
                // Trying again won't help if the saved memory doesn't fit the machine any more, and
                // nothing else can be changed while it is there. Say what the way out is.
                lastError = VMErrorInfo(
                    title: "Couldn't resume “\(name)”",
                    message: "\(error.localizedDescription)\n\nIf this keeps happening, choose Discard Saved State from the virtual machine's menu. It then starts up fresh, without what the guest had open."
                )
            } else {
                report(error, title: "Couldn't start “\(name)”")
            }
        }
    }

    /// Whether `backend` is still the one this machine runs on. After an `await`, the guest may have
    /// stopped by itself and been cleaned up in the meantime.
    private func isCurrent(_ backend: any VMBackend) -> Bool {
        self.backend === backend
    }

    /// Asks the guest to shut down. Falls back to a forced stop when the guest can't be asked.
    ///
    /// - Returns: How the guest was asked, or `nil` if it wasn't: it isn't running, or stopped meanwhile.
    @discardableResult
    public func shutDown() async -> ShutdownRequest? {
        guard activity == nil, state == .running, let backend else { return nil }
        if agent.isConnected {
            // Asked through its agent, a guest shuts down wherever it is in its startup and whatever is
            // on its screen. The power button below is for an agent that doesn't answer.
            state = .stopping
            expireShutdownRequest(after: shutdownRequestTimeout)
            if await agent.shutDown() { return .agent }
            guard isCurrent(backend), state == .stopping else { return nil }
        }
        if backend.canRequestStop {
            do {
                try backend.requestStop()
                state = .stopping
                expireShutdownRequest(after: shutdownRequestTimeout)
                return .powerButton
            } catch {
                // Fall through to a forced stop.
            }
        }
        await forceStop()
        return .forced
    }

    /// Sends at most one request and observes for `timeout`, without arming the ordinary shutdown's
    /// retry/expiry task or changing its UI state. Another invocation is an explicit new request.
    public func shutDownOnce(using mechanism: ShutdownMechanism, timeout: Duration = .seconds(30)) async -> SingleShutdownResult {
        guard state != .stopped else { return SingleShutdownResult(delivery: .alreadyStopped, state: state) }
        guard activity == nil else { return SingleShutdownResult(delivery: .busy, state: state) }
        guard state == .running, let backend else { return SingleShutdownResult(delivery: .unsupported, state: state) }
        guard timeout > .zero, !Task.isCancelled else { return SingleShutdownResult(delivery: .unknown, state: state) }
        let deadline = ContinuousClock.now + timeout
        let delivery: SingleShutdownResult.Delivery
        var requestError: String?
        switch mechanism {
        case .agent:
            guard configuration.automation.isAllowed else {
                return SingleShutdownResult(delivery: .unsupported, state: state, requestError: GuestJobError.notAllowed(name: name).localizedDescription)
            }
            guard agent.isConnected else { return SingleShutdownResult(delivery: .unsupported, state: state) }
            // An agent may still be running its shutdown utility when an ordinary request would expire.
            if let answer = await agent.shutDownResult(timeout: deadline - .now) {
                delivery = answer.ok ? .accepted : .rejected
                requestError = answer.error.map { ShownText.line($0, limit: 500) }
            } else {
                delivery = .unknown
            }
        case .powerButton:
            guard backend.canRequestStop else { return SingleShutdownResult(delivery: .unsupported, state: state) }
            // Some backends enqueue the button press and return before its delivery is known.
            // Even a throw cannot establish that a backend sent nothing.
            do {
                try backend.requestStop()
            } catch {
                requestError = error.localizedDescription
            }
            delivery = .unknown
        }
        if delivery != .rejected, state != .stopped, !Task.isCancelled, ContinuousClock.now < deadline {
            // A wait can last a day. Wake only on a state change, cancellation or the deadline.
            let states = Observations { self.state }
            await withTaskGroup(of: Void.self) { group in
                group.addTask { for await state in states where state == .stopped { return } }
                group.addTask { try? await Task.sleep(until: deadline) }
                await group.next()
                group.cancelAll()
            }
        }
        return SingleShutdownResult(delivery: delivery, state: state,
                                    timedOut: state != .stopped && ContinuousClock.now >= deadline, requestError: requestError)
    }

    private func expireShutdownRequest(after timeout: Duration) {
        shutdownRequestExpiry?.cancel()
        let repeatInterval = configuration.asksBeforeShuttingDown ? nil : shutdownRequestRepeatInterval
        shutdownRequestExpiry = Task { [weak self] in
            let deadline = ContinuousClock.now + timeout
            while let repeatInterval, ContinuousClock.now + repeatInterval < deadline {
                try? await Task.sleep(for: repeatInterval)
                guard !Task.isCancelled, let self, state == .stopping else { return }
                if let backend, backend.canRequestStop {
                    try? backend.requestStop()
                }
            }
            try? await Task.sleep(until: deadline)
            guard !Task.isCancelled, let self, state == .stopping else { return }
            // Whatever the guest does from here on is its own doing, not a restart we asked for.
            restartsAfterStop = false
            shutdownConfirmation = nil
            state = .running
        }
    }

    /// Stops the machine immediately, like pulling the power cord.
    public func forceStop() async {
        guard activity == nil else { return }
        await performForceStop()
    }

    private func performForceStop() async {
        guard state.isActive, let backend else { return }
        shutdownConfirmation = nil
        state = .stopping
        do {
            try await backend.stop()
        } catch {
            report(error, title: "Couldn't stop “\(name)”")
        }
        finishStop()
    }

    public func pause() async {
        guard activity == nil, !isChangingPause, state == .running, let backend else { return }
        isChangingPause = true
        defer { isChangingPause = false }
        do {
            try await backend.pause()
            guard isCurrent(backend), state == .running else { return }
            state = .paused
        } catch {
            report(error, title: "Couldn't pause “\(name)”")
        }
    }

    public func resume() async {
        guard activity == nil, !isChangingPause, state == .paused, let backend else { return }
        isChangingPause = true
        defer { isChangingPause = false }
        do {
            try await backend.resume()
            guard isCurrent(backend), state == .paused else { return }
            state = .running
            // The guest's clock stood still while it was paused.
            isGuestClockStale = true
            clockStandstills += 1
            Task { await lookAfterGuest() }
        } catch {
            report(error, title: "Couldn't resume “\(name)”")
        }
    }

    /// Saves the guest's state to disk and releases its memory.
    public func suspend() async {
        guard activity == nil else { return }
        do {
            try await performSuspend()
        } catch {
            report(error, title: "Couldn't suspend “\(name)”")
        }
    }

    /// Suspends a running or paused machine. If that fails, the machine is left as it was.
    private func performSuspend() async throws {
        guard state == .running || state == .paused, let backend else { return }
        guard backend.canSaveState else {
            throw VMError.invalidConfiguration("“\(name)” uses GPU acceleration, which can't save running graphics state. Shut it down before taking a snapshot or quitting SwiftVM.")
        }
        let wasRunning = state == .running
        state = .suspending
        do {
            // If this fails, the guest carries on with its USB devices: they stay where they are until it
            // has stopped, or the engine plugs them in again. They aren't part of what is saved. This
            // Mac has them back once the guest is gone, and the guest finds them unplugged when it comes
            // back.
            if wasRunning {
                try await backend.pause()
            }
            try await backend.saveState(to: bundle.savedStateURL)
            guard let memory = PackageOwnership.SavedState(in: bundle) else { throw PackageOwnership.Problem.changedSavedState }
            try await backend.stop()
            guard isCurrent(backend) else {
                // It stopped on its own account while being saved; what was saved is of no use.
                bundle.removeSavedState()
                throw VMError.invalidConfiguration("“\(name)” stopped while it was being suspended.")
            }
            savedState = memory
            tearDownBackend()
            state = .suspended
            refreshDiskUsage()
        } catch {
            bundle.removeSavedState()
            // A guest that shut itself down or crashed in the meantime has been cleaned up already and
            // is not coming back.
            guard isCurrent(backend) else { throw error }
            if wasRunning {
                try? await backend.resume()
                guard isCurrent(backend) else { throw error }
                state = .running
            } else {
                state = .paused
            }
            throw error
        }
    }

    /// Shuts the guest down and starts it again once it has. Returns as ``shutDown()`` does.
    @discardableResult
    public func restart() async -> ShutdownRequest? {
        guard activity == nil, state == .running else { return nil }
        restartsAfterStop = true
        return await shutDown()
    }

    /// Throws away the suspended state so the next start is a cold boot.
    public func discardSavedState() {
        guard activity == nil, state == .suspended else { return }
        do {
            let ownership = try claimPackage()
            defer { withExtendedLifetime(ownership) {} }
            try FileManager.default.removeItem(at: bundle.savedStateURL)
            savedState = nil
            state = .stopped
        } catch {
            report(error, title: "Couldn't discard saved state of “\(name)”")
        }
    }

    // MARK: Snapshots

    /// Saves the machine's current state as a snapshot.
    ///
    /// A running guest is suspended for the moment it takes and then carries on; its memory becomes part of
    /// the snapshot. That is the only way to be sure the disks are complete on the host: everything the
    /// guest has written is only guaranteed to be in the image files once the machine has let go of them.
    @discardableResult
    public func takeSnapshot(named name: String? = nil) async throws -> VMSnapshot {
        try begin(.takingSnapshot)
        defer { activity = nil; activityOwnership = nil }

        // A snapshot covers the machine's own disks. A drive the guest can write to is a file elsewhere
        // that goes on changing, and a guest brought back with its memory would write what it remembers
        // of that drive over what is on it by then.
        let holdsMemory = state.isActive || bundle.hasSavedState
        if holdsMemory, let image = configuration.removableImages.first(where: { !$0.readOnly }) {
            throw VMError.invalidConfiguration(
                "“\(image.name)” is attached and the guest can write to it, but a snapshot can't cover it. Eject it, or shut down “\(self.name)”, before taking the snapshot."
            )
        }

        let wasPaused = state == .paused
        let wasActive = state == .running || wasPaused
        if wasActive, let device = usbDevices.first {
            // A running guest is suspended for the moment the snapshot takes, which unplugs its USB
            // devices: it wouldn't come back as it was, and a snapshot can't cover what is on a device.
            throw VMError.invalidConfiguration(
                "“\(self.name)” has the USB device “\(device.name)”, which a snapshot can't cover. Eject it in the guest and detach it, or shut down “\(self.name)”, before taking the snapshot."
            )
        }
        if wasActive, isHostLocked() {
            // The guest would be suspended for the snapshot and then stay that way until someone unlocks
            // the Mac. Better to leave it running and say so.
            throw VMError.invalidConfiguration(
                "This Mac is locked. “\(self.name)” would have to be suspended for the snapshot and couldn't be resumed until the Mac is unlocked. Unlock it first, or shut the virtual machine down."
            )
        }
        let ownership = try claimPackage()
        activityOwnership = ownership
        if wasActive {
            try await performSuspend()
        }
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let snapshotName = trimmed.isEmpty ? VMSnapshot.defaultName(avoiding: snapshots) : trimmed
        let result: Result<VMSnapshot, any Error>
        do {
            if wasActive {
                try await ownership.waitForReleasedResources(for: configuration)
                try ownership.requireMatches(bundle)
                try ownership.requireSavedState(savedState, in: bundle)
            }
            let (bundle, configuration) = (bundle, configuration)
            let snapshot = try await Task.detached { try bundle.takeSnapshot(named: snapshotName, of: configuration) }.value
            snapshots.append(snapshot)
            result = .success(snapshot)
        } catch {
            result = .failure(error)
        }
        if wasActive {
            // Whether or not the snapshot worked out, the guest goes back to what it was doing.
            await performStart(carryingOn: true, retaining: ownership)
            if wasPaused, state == .running, let backend, (try? await backend.pause()) != nil {
                state = .paused
            }
        }
        return try result.get()
    }

    /// Goes back to a snapshot, discarding everything the guest has done since. A running guest is stopped.
    ///
    /// Afterwards the machine is suspended if the snapshot holds the guest's memory, otherwise shut down.
    public func revert(to snapshot: VMSnapshot) async throws {
        try begin(.reverting)
        defer { activity = nil; activityOwnership = nil }

        // Get the snapshot's files ready first. If it can't be used, the guest carries on untouched.
        let bundle = bundle
        let ownership = try claimPackage()
        if runtimeOwnership != nil { try ownership.requireConfiguration(configuration, in: bundle) }
        activityOwnership = ownership
        let staged = try await Task.detached { try bundle.stageRestore(of: snapshot) }.value
        defer {
            // A replacement at the same path may have a restore of its own in progress.
            if (try? ownership.requireMatches(bundle)) != nil { bundle.removeRestoreLeftovers() }
        }
        await performForceStop()
        guard !state.isActive else { throw VMError.notStopped(name: name, state) }
        try await ownership.waitForReleasedResources(for: configuration)
        try ownership.requireMatches(bundle)

        // From here on the files change. However this ends, the machine is what its files say it is.
        defer {
            savedState = PackageOwnership.SavedState(in: bundle)
            state = savedState == nil ? .stopped : .suspended
            refreshDiskUsage()
        }
        let current = configuration
        try await Task.detached { try bundle.commitRestore(staged, replacing: current) }.value

        let reverted = configuration.reverted(to: snapshot)
        do {
            try bundle.save(reverted)
        } catch {
            // The saved memory expects the snapshot's hardware. Without that configuration it can only
            // fail to resume, so the machine is left to boot from the snapshot's disk instead.
            bundle.removeSavedState()
            throw error
        }
        configuration = reverted
        onConfigurationChange?(self)
    }

    /// Gives a snapshot another name. An empty name leaves it as it is.
    public func renameSnapshot(_ snapshot: VMSnapshot, to name: String) throws {
        if let activity {
            throw VMError.busy(name: self.name, activity)
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = snapshots.firstIndex(where: { $0.id == snapshot.id }) else { return }
        let ownership = try claimPackage()
        defer { withExtendedLifetime(ownership) {} }
        var renamed = snapshots[index]
        renamed.name = trimmed
        try bundle.saveSnapshot(renamed)
        snapshots[index] = renamed
    }

    public func deleteSnapshot(_ snapshot: VMSnapshot) throws {
        if let activity {
            throw VMError.busy(name: name, activity)
        }
        let ownership = try claimPackage()
        defer { withExtendedLifetime(ownership) {} }
        try bundle.removeSnapshot(snapshot.id)
        snapshots.removeAll { $0.id == snapshot.id }
    }

    /// Runs `operation` on a machine that is shut down and keeps it that way until the operation is over.
    public func whileStopped<T>(_ activity: VMActivity, _ operation: () async throws -> T) async throws -> T {
        try begin(activity)
        defer {
            self.activity = nil
            activityOwnership = nil
            activityProgress = nil
        }
        guard state == .stopped else { throw VMError.notStopped(name: name, state) }
        activityOwnership = try claimPackage()
        return try await operation()
    }

    /// Runs `operation` on the machine's files in whatever state the machine is, and keeps it in that
    /// state until the operation is over: a guest that is up stays up. For work that only reads what
    /// the guest doesn't write to, such as a snapshot.
    func whileClaimed<T>(_ activity: VMActivity, _ operation: () async throws -> T) async throws -> T {
        try begin(activity)
        defer {
            self.activity = nil
            activityOwnership = nil
            activityProgress = nil
        }
        activityOwnership = try claimPackage()
        return try await operation()
    }

    /// Holds the same claim across a settings change and the other files it must keep in sync.
    public func withPackageOwnership(_ operation: () throws -> Void) throws {
        let previous = activityOwnership
        activityOwnership = try claimPackage()
        defer { activityOwnership = previous }
        try operation()
    }

    private func claimPackage() throws -> PackageOwnership {
        if let ownership = runtimeOwnership ?? activityOwnership {
            try ownership.requireMatches(bundle)
            return ownership
        }
        guard !isAboutToRestart else { throw PackageOwnership.Problem.inUse }
        let ownership = try PackageOwnership(in: bundle, configuration: configuration)
        try ownership.requireSavedState(savedState, in: bundle)
        return ownership
    }

    /// Claims the machine for work on its files. Throws if it is already claimed or in the middle of
    /// starting up or shutting down.
    private func begin(_ activity: VMActivity) throws {
        if let current = self.activity {
            throw VMError.busy(name: name, current)
        }
        // A USB device that is on its way to the guest isn't on its list yet, and a snapshot goes by that list.
        guard !state.isTransitioning, !isAboutToRestart, !isChangingPause, usbDevicesOnTheirWay == 0 else {
            throw VMError.invalidConfiguration("“\(name)” is busy starting up or shutting down. Try again in a moment.")
        }
        self.activity = activity
        activityProgress = nil
    }

    // MARK: Backend events

    private func handle(_ event: VMBackendEvent) {
        switch event {
        case .guestDidStop, .guestDidRestart:
            finishStop(restarting: restartsAfterStop || event.isRestart)
        case .stoppedWithError(let message):
            // QEMU can end abruptly during a requested restart or after Windows finishes setup.
            let restart = restartsAfterStop || finishesWindowsSetupAtStop
            finishStop(restarting: restart)
            if !restart {
                lastError = VMErrorInfo(title: "“\(name)” stopped unexpectedly", message: message)
            }
        case .networkDisconnected(let message):
            lastError = VMErrorInfo(title: "Network disconnected in “\(name)”", message: message)
        case .usbDeviceDisconnected(let id):
            // Pulling a device out is nothing to report.
            usbDevices.removeAll { $0.id == id }
        case .displaySizeRequested(let width, let height, let scale):
            // Kept for an agent that isn't there yet, or connects again.
            requestedDisplaySize = (width, height, scale)
            agent.sendDisplaySize(width: width, height: height, scale: scale)
        case .displaySizeWanted(let size):
            wantedDisplaySize = size
        case .displayResized(let width, let height):
            displaySize = DisplayPixels(width: width, height: height, scale: startingDisplaySize.scale)
        }
    }

    /// Updates or clears the progress of one drag-and-drop file transfer.
    public func setFileTransfer(_ progress: FileTransferProgress?, id: UUID) {
        if let progress {
            guard state.isActive else { return }
            if let index = fileTransfers.firstIndex(where: { $0.id == id }) {
                fileTransfers[index].progress = progress
            } else {
                fileTransfers.append((id: id, progress: progress))
            }
        } else {
            fileTransfers.removeAll { $0.id == id }
        }
    }

    private func finishStop(restarting: Bool = false) {
        restartsAfterStop = false
        shutdownConfirmation = nil
        fileTransfers.removeAll()
        shutdownRequestExpiry?.cancel()
        shutdownRequestExpiry = nil
        // The setup disc and configuration still need this run's ownership.
        if finishesWindowsSetupAtStop {
            finishesWindowsSetupAtStop = false
            finishWindowsSetup()
        }
        if restarting, activity != .reverting, let ownership = runtimeOwnership {
            isAboutToRestart = true
            Task {
                do {
                    try await ownership.waitForReleasedResources(for: configuration)
                    isAboutToRestart = false
                    await performStart(retaining: ownership)
                } catch {
                    isAboutToRestart = false
                    report(error, title: "Couldn't restart “\(name)”")
                }
            }
        }
        tearDownBackend()
        state = .stopped
        refreshDiskUsage()
    }

    private func tearDownBackend() {
        guard backend != nil else { runtimeOwnership = nil; return }
        canResizeWindowsDisplay = false
        requestedDisplaySize = nil
        wantedDisplaySize = nil
        displaySize = nil
        agent.stop()
        isGuestClockStale = false
        hasAgentMountedSharedFolders = false
        // A machine that is gone holds no device: this Mac has them back.
        usbDevices = []
        clearUsage()
        backend?.eventHandler = nil
        backend?.invalidate()
        backend = nil
        runtimeOwnership = nil
        console.disconnect()
        backendProvider?.backendDidStop(for: self)
    }

    private func report(_ error: any Error, title: String) {
        lastError = VMErrorInfo(title: title, message: error.localizedDescription)
    }
}
