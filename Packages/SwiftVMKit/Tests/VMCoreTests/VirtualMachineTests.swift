import AppKit
import Foundation
import GuestChannel
import Testing
@testable import VMCore

@MainActor
final class FakeBackend: VMBackend {
    var eventHandler: (@MainActor (VMBackendEvent) -> Void)?
    let displayView = NSView()
    var canRequestStop = true
    var canSaveState = true
    var pauseCount = 0
    var saveCount = 0
    var afterSaving: (() throws -> Void)?
    /// The options of every start attempt, in order.
    var starts: [VMStartOptions] = []
    var startError: (any Error)?

    func start(options: VMStartOptions) async throws {
        starts.append(options)
        if let startError { throw startError }
    }

    /// How many times the guest was asked to shut down.
    var stopRequests = 0
    var forceStops = 0
    var requestError: (any Error)?

    func requestStop() throws {
        stopRequests += 1
        if let requestError { throw requestError }
    }
    func stop() async throws { forceStops += 1 }
    func pause() async throws { pauseCount += 1 }
    func resume() async throws {}
    func saveState(to url: URL) async throws {
        saveCount += 1
        try Data("state".utf8).write(to: url)
        try afterSaving?()
    }
    var networkError: (any Error)?
    var connectionChanges: [Bool] = []
    func setNetworkInterface(_ id: UUID, connected: Bool) throws {
        if let networkError { throw networkError }
        connectionChanges.append(connected)
    }
    func setSharedFolders(_ folders: [SharedFolder]) throws {}
    func invalidate() {}

    /// Drives plugged into the running guest, in order.
    var drives: [RemovableImage] = []
    var driveError: (any Error)?
    var capturesSystemKeys: Bool?
    var liveDisplayResizing = false
    var displayRequests: [DisplayPixels] = []

    func setLiveDisplayResizing(_ enabled: Bool) { liveDisplayResizing = enabled }

    func requestDisplaySize(width: Int, height: Int, scale: Double) {
        displayRequests.append(DisplayPixels(width: width, height: height, scale: scale))
    }

    func attachRemovableImage(_ image: RemovableImage) async throws {
        if let driveError { throw driveError }
        drives.append(image)
    }

    func detachRemovableImage(_ id: UUID) async throws {
        if let driveError { throw driveError }
        drives.removeAll { $0.id == id }
    }

    func setCapturesSystemKeys(_ capturesSystemKeys: Bool) {
        self.capturesSystemKeys = capturesSystemKeys
    }

    func connectToGuest(port: UInt32) async throws -> FileHandle {
        throw POSIXError(.ECONNRESET)
    }

    /// The process that runs the guest: this one, for the tests to read.
    var hostProcess: pid_t?
    func hostProcessID() async -> pid_t? { hostProcess }
}

@MainActor
final class FakeProvider: VMBackendProvider {
    let backend = FakeBackend()

    func makeBackend(for machine: VirtualMachine, console: SerialConsole.GuestEnd, ownership: PackageOwnership) async throws -> any VMBackend { backend }
    func backendDidStop(for machine: VirtualMachine) {}
}

@MainActor
@Suite struct VirtualMachineStartTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: "swiftvm-tests-\(UUID().uuidString)")
    private let provider = FakeProvider()
    private let account = GuestProvisioning(fullName: "Test User", userName: "tester", password: "secret")

    private func makeMachine(family: GuestFamily = .macOS) throws -> VirtualMachine {
        let configuration = VMConfiguration(name: "Mac", os: GuestOS(family: family), cpuCount: 4, memorySize: 8 << 30, disks: [])
        let bundle = try VMBundle.create(at: directory.appending(path: "\(UUID().uuidString).swiftvm"), configuration: configuration)
        if family == .macOS { try Data("aux".utf8).write(to: bundle.auxiliaryStorageURL) }
        let machine = try VirtualMachine(bundle: bundle)
        machine.backendProvider = provider
        machine.isHostLocked = { false }
        return machine
    }

    @Test func handsOverTheAccountOnTheFirstStartOnly() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try makeMachine()
        machine.pendingProvisioning = account

        await machine.start()
        #expect(machine.state == .running)
        #expect(provider.backend.starts == [VMStartOptions(provisioning: account)])
        #expect(machine.pendingProvisioning == nil)
        #expect(machine.configuration.installation.isProvisioned)
        // The flag is on disk, so a relaunched app doesn't offer an account again either.
        #expect(try machine.bundle.loadConfiguration().installation.isProvisioned)

        await machine.forceStop()
        machine.pendingProvisioning = account
        await machine.start()
        #expect(provider.backend.starts.last == VMStartOptions())
    }

    /// The window, the menu bar and `swiftvm stats` show what the guest's process takes, from its
    /// second reading on, and nothing once the guest has stopped.
    @Test func readsTheUsageOfTheGuestsProcessWhileItRuns() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try makeMachine()
        provider.backend.hostProcess = getpid()

        await machine.sampleUsage()
        #expect(machine.usage == nil)

        await machine.start()
        await machine.sampleUsage()
        #expect(machine.usage == nil)
        try await Task.sleep(for: .milliseconds(50))
        await machine.sampleUsage()
        let usage = try #require(machine.usage)
        #expect(usage.memoryBytes > 0)
        #expect(usage.cpuPercent >= 0)

        await machine.forceStop()
        #expect(machine.usage == nil)
        // A stopped machine's last reading isn't taken for the start of the next run's.
        await machine.start()
        await machine.sampleUsage()
        #expect(machine.usage == nil)
    }

    @Test func nothingStartsOnceTheLibraryIsClosedForStarts() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = VMLibrary(rootDirectory: directory.appending(path: "library"))
        library.backendProvider = provider
        let configuration = VMConfiguration(name: "Mac", os: GuestOS(family: .macOS), cpuCount: 4, memorySize: 8 << 30, disks: [])
        let bundle = try VMBundle.create(at: library.availableBundleURL(forName: "Mac"), configuration: configuration)
        try Data("aux".utf8).write(to: bundle.auxiliaryStorageURL)
        let machine = try library.add(bundle)
        machine.isHostLocked = { false }

        library.allowsStarting = false
        await machine.start()
        #expect(machine.state == .stopped)
        #expect(provider.backend.starts.isEmpty)
        #expect(machine.lastError == nil)

        // A suspended machine is left with its saved memory, to be resumed another time.
        library.allowsStarting = true
        await machine.start()
        await machine.suspend()
        #expect(machine.state == .suspended)
        library.allowsStarting = false
        await machine.start()
        #expect(machine.state == .suspended)
        #expect(machine.bundle.hasSavedState)
        #expect(provider.backend.starts.count == 1)
    }

    @Test func aRunningMachineWhoseBundleIsDeletedIsKeptUntilItStops() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = VMLibrary(rootDirectory: directory.appending(path: "library"))
        library.backendProvider = provider
        let configuration = VMConfiguration(name: "Mac", os: GuestOS(family: .macOS), cpuCount: 4, memorySize: 8 << 30, disks: [])
        let bundle = try VMBundle.create(at: library.availableBundleURL(forName: "Mac"), configuration: configuration)
        try Data("aux".utf8).write(to: bundle.auxiliaryStorageURL)
        let machine = try library.add(bundle)
        machine.isHostLocked = { false }
        await machine.start()
        try #require(machine.state == .running)
        var changes = 0
        library.onChange = { changes += 1 }

        try FileManager.default.removeItem(at: machine.bundle.url)
        for _ in 0..<300 where changes == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(changes > 0)
        #expect(library.machine(id: machine.id) === machine)
        #expect(machine.state == .running)

        await machine.forceStop()
        for _ in 0..<300 where !library.machines.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(library.machines.isEmpty)
        #expect(library.unavailableMachines.isEmpty)
    }

    @Test func changingTheBridgeRequiresAShutDownGuestButTheCableCanChangeLive() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try makeMachine()
        try machine.updateConfiguration { $0.networkInterfaces = [NetworkInterfaceConfiguration()] }
        await machine.start()
        try #require(machine.state == .running)
        #expect(throws: VMError.self) {
            try machine.updateConfiguration { $0.networkInterfaces[0].bridgedInterfaceIdentifier = "en0" }
        }
        #expect(try machine.bundle.loadConfiguration().networkInterfaces[0].usesSharedNetwork)
        try machine.updateConfiguration { $0.networkInterfaces[0].isConnected = false }
        #expect(!machine.configuration.networkInterfaces[0].isConnected)
        provider.backend.networkError = VMError.invalidConfiguration("The bridge adapter was removed.")
        #expect(throws: VMError.self) {
            try machine.updateConfiguration { $0.networkInterfaces[0].isConnected = true }
        }
        #expect(!machine.configuration.networkInterfaces[0].isConnected)
        #expect(try !machine.bundle.loadConfiguration().networkInterfaces[0].isConnected)
        provider.backend.networkError = nil
        try machine.updateConfiguration { $0.networkInterfaces[0].isConnected = true }
        #expect(provider.backend.connectionChanges == [false, true])
        #expect(try machine.bundle.loadConfiguration().networkInterfaces[0].isConnected)
        await machine.suspend()
        try #require(machine.state == .suspended)
        #expect(throws: VMError.self) {
            try machine.updateConfiguration { $0.networkInterfaces[0].bridgedInterfaceIdentifier = "en0" }
        }
        machine.discardSavedState()
        try #require(machine.state == .stopped)
        try machine.updateConfiguration { $0.networkInterfaces[0].bridgedInterfaceIdentifier = "en0" }
        #expect(try machine.bundle.loadConfiguration().networkInterfaces[0].bridgedInterfaceIdentifier == "en0")
    }

    @Test func aMACAddressCannotChangeUntilTheGuestHasShutDown() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try makeMachine(family: .linux)
        let original = "02:11:22:33:44:55"
        let replacement = "02:aa:bb:cc:dd:ee"
        try machine.updateConfiguration { $0.networkInterfaces = [NetworkInterfaceConfiguration(macAddress: original)] }
        try await machine.whileStopped(.duplicating) { () -> Void in
            #expect(throws: VMError.self) {
                try machine.updateConfiguration { $0.networkInterfaces[0].macAddress = replacement }
            }
        }
        #expect(machine.configuration.networkInterfaces[0].macAddress == original)
        await machine.start()
        try #require(machine.state == .running)
        #expect(throws: VMError.self) {
            try machine.updateConfiguration { $0.networkInterfaces[0].macAddress = replacement }
        }
        await machine.pause()
        try #require(machine.state == .paused)
        #expect(throws: VMError.self) {
            try machine.updateConfiguration { $0.networkInterfaces[0].macAddress = replacement }
        }
        await machine.suspend()
        try #require(machine.state == .suspended)
        #expect(throws: VMError.self) {
            try machine.updateConfiguration { $0.networkInterfaces[0].macAddress = replacement }
        }
        #expect(machine.configuration.networkInterfaces[0].macAddress == original)
        #expect(try machine.bundle.loadConfiguration().networkInterfaces[0].macAddress == original)
        machine.discardSavedState()
        try machine.updateConfiguration { $0.networkInterfaces[0].macAddress = replacement }
        #expect(try VirtualMachine(bundle: machine.bundle).configuration.networkInterfaces[0].macAddress == replacement)
    }

    @Test func keepsTheAccountWhenTheFirstStartFails() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try makeMachine()
        machine.pendingProvisioning = account
        provider.backend.startError = VMError.invalidConfiguration("no")

        await machine.start()
        #expect(machine.state == .stopped)
        #expect(machine.lastError != nil)
        #expect(machine.pendingProvisioning == account)
        #expect(!machine.configuration.installation.isProvisioned)

        provider.backend.startError = nil
        await machine.start()
        #expect(provider.backend.starts.last?.provisioning == account)
        #expect(machine.configuration.installation.isProvisioned)
    }

    @Test func recoveryStartLeavesTheAccountForTheRealFirstBoot() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try makeMachine()
        machine.pendingProvisioning = account

        await machine.start(inRecovery: true)
        #expect(provider.backend.starts == [VMStartOptions(startsInRecovery: true)])
        #expect(machine.pendingProvisioning == account)
        #expect(!machine.configuration.installation.isProvisioned)
    }

    @Test func resumesFromSavedStateWithoutOtherOptions() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try makeMachine()
        await machine.start()
        await machine.suspend()
        #expect(machine.state == .suspended)

        await machine.start(inRecovery: true)
        #expect(machine.state == .running)
        #expect(provider.backend.starts.last == VMStartOptions(savedState: machine.bundle.savedStateURL))
        #expect(!machine.bundle.hasSavedState)
    }

    @Test(arguments: [false, true])
    func aFailedSnapshotCopyStillResumesTheGuest(wasPaused: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try makeMachine()
        await machine.start()
        if wasPaused { await machine.pause() }
        try Data().write(to: machine.bundle.url.appending(path: "snapshots"))
        await #expect(throws: CocoaError.self) { try await machine.takeSnapshot() }
        #expect(provider.backend.starts.last == VMStartOptions(savedState: machine.bundle.savedStateURL))
        #expect(machine.state == (wasPaused ? .paused : .running))
        #expect(machine.snapshots.isEmpty)
    }

    @Test func aFailedReleaseProbeCannotResumeWithoutTheRequiredFiles() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try makeMachine()
        await machine.start()
        // Fail the release probe only after the guest has been suspended for its snapshot.
        let auxiliaryStorage = machine.bundle.auxiliaryStorageURL
        provider.backend.afterSaving = {
            try FileManager.default.removeItem(at: auxiliaryStorage)
        }
        await #expect(throws: POSIXError(.ENOENT)) { try await machine.takeSnapshot(named: "Failed") }
        #expect(provider.backend.starts.count == 1)
        #expect(machine.lastError != nil)
        #expect(machine.state == .suspended)
        #expect(machine.bundle.hasSavedState)
        #expect(machine.snapshots.isEmpty)
    }

    @Test(arguments: [GuestFamily.linux, .windows])
    func unsaveableGraphicsRejectsSuspendAndLiveSnapshotsBeforePausing(family: GuestFamily) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try makeMachine(family: family)
        provider.backend.canSaveState = false
        await machine.start()
        #expect(!machine.canSuspend)
        await machine.suspend()
        #expect(machine.state == .running)
        #expect(machine.lastError != nil)
        await #expect(throws: VMError.self) { try await machine.takeSnapshot(named: "Running") }
        #expect(provider.backend.pauseCount == 0)
        #expect(provider.backend.saveCount == 0)
        #expect(!machine.bundle.hasSavedState)
        #expect(machine.snapshots.isEmpty)
        await machine.forceStop()
        let snapshot = try await machine.takeSnapshot(named: "Shut down")
        #expect(machine.snapshots.contains { $0.id == snapshot.id })
    }
}

@MainActor
@Suite struct WindowsDisplayTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: "swiftvm-display-\(UUID())")
    private let provider = FakeProvider()
    private let retina = DisplayPixels(width: 5120, height: 2880, scale: 2)

    private func makeMachine(adapter: DisplayAdapter, automaticallyResizes: Bool) async throws -> VirtualMachine {
        let configuration = VMConfiguration(
            name: "Windows", os: GuestOS(family: .windows), engine: .qemu, cpuCount: 2, memorySize: 4 << 30, disks: [],
            display: DisplayConfiguration(widthInPixels: retina.width, heightInPixels: retina.height,
                                          pixelsPerInch: 144, automaticallyResizes: automaticallyResizes, adapter: adapter)
        )
        let machine = try VirtualMachine(bundle: VMBundle.create(at: directory, configuration: configuration))
        machine.backendProvider = provider
        machine.isHostLocked = { false }
        await machine.start()
        return machine
    }

    private func connect(_ machine: VirtualMachine, features: [String]) async throws -> FileHandle {
        machine.agent.stop()
        var descriptors: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0)
        let app = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
        let peer = FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
        let hello = GuestMessageCoding.line(for: AgentMessage.hello(AgentHello(agent: "1.9", features: features)))
        _ = ByteRelay.writeAll(ArraySlice(hello), to: peer.fileDescriptor)
        machine.agent.start { app }
        try #require(await machine.agent.waitUntilConnected(timeout: .seconds(5)))
        return peer
    }

    private nonisolated static func nextDisplaySize(from descriptor: Int32) -> DisplayPixels? {
        var framer = GuestMessageFramer()
        for _ in 0..<50 {
            var waiting = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&waiting, 1, 100) >= 0 else { return nil }
            if waiting.revents == 0 { continue }
            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = read(descriptor, &buffer, buffer.count)
            guard count > 0, let lines = try? framer.receive(Data(buffer.prefix(count))) else { return nil }
            for line in lines {
                guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      message["type"] as? String == "display-size",
                      let width = message["width"] as? Int, let height = message["height"] as? Int,
                      let scale = message["scale"] as? Double else { continue }
                return DisplayPixels(width: width, height: height, scale: scale)
            }
        }
        return nil
    }

    @Test(arguments: [DisplayAdapter.virtioGPU, .virtioGPU3D])
    func aFixedRetinaDisplayRequestsBothItsDeviceModeAndWindowsScale(adapter: DisplayAdapter) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await makeMachine(adapter: adapter, automaticallyResizes: false)
        defer { machine.agent.stop() }
        let features = [GuestFeature.displaySize] + (adapter == .virtioGPU3D ? [GuestFeature.liveDisplayResize] : [])
        let peer = try await connect(machine, features: features)
        defer { try? peer.close() }
        let descriptor = peer.fileDescriptor
        #expect(provider.backend.displayRequests == [retina])
        #expect(await Task.detached { Self.nextDisplaySize(from: descriptor) }.value == retina)
        #expect(!machine.configuration.display.automaticallyResizes)
    }

    @Test func liveResizingRequiresFreshDriverSupport() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await makeMachine(adapter: .virtioGPU3D, automaticallyResizes: true)
        defer { machine.agent.stop() }
        let wanted = DisplayPixels(width: 3840, height: 2400, scale: 2)
        provider.backend.eventHandler?(.displaySizeWanted(wanted))
        let old = try await connect(machine, features: [GuestFeature.displaySize, GuestFeature.acceleratedDisplay])
        defer { try? old.close() }
        #expect(machine.startsAtDisplaySize)
        #expect(!provider.backend.liveDisplayResizing)
        #expect(provider.backend.displayRequests.isEmpty)

        let current = try await connect(machine, features: [GuestFeature.displaySize, GuestFeature.liveDisplayResize])
        defer { try? current.close() }
        #expect(!machine.startsAtDisplaySize)
        #expect(provider.backend.liveDisplayResizing)
        #expect(provider.backend.displayRequests == [wanted])

        machine.agent.stop()
        #expect(machine.startsAtDisplaySize)
        #expect(!provider.backend.liveDisplayResizing)
        let reconnected = try await connect(machine, features: [GuestFeature.displaySize, GuestFeature.acceleratedDisplay])
        defer { try? reconnected.close() }
        #expect(machine.startsAtDisplaySize)
        #expect(!provider.backend.liveDisplayResizing)
        #expect(provider.backend.displayRequests == [wanted])
    }

    @Test func aNewRunDoesNotReuseThePreviousRunsDisplayRequest() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await makeMachine(adapter: .virtioGPU3D, automaticallyResizes: true)
        defer { machine.agent.stop() }
        provider.backend.eventHandler?(.displaySizeRequested(width: 1920, height: 1080, scale: 1))
        await machine.forceStop()
        await machine.start()
        let peer = try await connect(machine, features: [GuestFeature.displaySize, GuestFeature.liveDisplayResize])
        defer { try? peer.close() }
        #expect(provider.backend.displayRequests == [retina])
    }
}

@MainActor
@Suite struct VirtualMachineShutdownTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: "swiftvm-tests-\(UUID().uuidString)")
    private let provider = FakeProvider()

    private func makeRunningMachine(family: GuestFamily = .macOS) async throws -> VirtualMachine {
        let configuration = VMConfiguration(name: "Mac", os: GuestOS(family: family), cpuCount: 4, memorySize: 8 << 30, disks: [])
        let bundle = try VMBundle.create(at: directory.appending(path: "\(UUID().uuidString).swiftvm"), configuration: configuration)
        if family == .macOS { try Data("aux".utf8).write(to: bundle.auxiliaryStorageURL) }
        let machine = try VirtualMachine(bundle: bundle)
        machine.backendProvider = provider
        machine.isHostLocked = { false }
        await machine.start()
        return machine
    }

    private func wait(for machine: VirtualMachine, toBe state: VMState) async {
        for _ in 0..<200 where machine.state != state {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func startsAgainWhenTheGuestRestartsItself() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await makeRunningMachine(family: .windows)

        // QEMU ends when the guest restarts, so that the next run gets the hardware configured by then.
        provider.backend.eventHandler?(.guestDidRestart)
        await wait(for: machine, toBe: .running)
        #expect(machine.state == .running)
        #expect(provider.backend.starts.count == 2)
        #expect(machine.lastError == nil)
    }

    @Test func aRestartWaitsForNativeLocksAfterTheBackendIsGone() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await makeRunningMachine()
        let file = open(machine.bundle.auxiliaryStorageURL.path, O_RDONLY | O_CLOEXEC)
        try #require(file >= 0)
        defer { close(file) }
        try #require(flock(file, LOCK_EX | LOCK_NB) == 0)
        provider.backend.eventHandler?(.guestDidRestart)
        // The framework still owns the file after the guest has stopped.
        try await Task.sleep(for: .milliseconds(50))
        #expect(provider.backend.starts.count == 1)
        #expect(machine.lastError == nil)
        #expect(throws: PackageOwnership.Problem.inUse) {
            try PackageOwnership(in: machine.bundle, configuration: machine.configuration)
        }
        try #require(flock(file, LOCK_UN) == 0)
        await wait(for: machine, toBe: .running)
        #expect(machine.state == .running)
        #expect(provider.backend.starts.count == 2)
        await machine.forceStop()
    }

    @Test func aRestartThatEndsInACrashStillStartsTheGuest() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await makeRunningMachine(family: .windows)

        // QEMU can end abruptly while the guest shuts down for the restart that was asked for.
        await machine.restart()
        provider.backend.eventHandler?(.stoppedWithError("QEMU stopped unexpectedly."))
        await wait(for: machine, toBe: .running)
        #expect(provider.backend.starts.count == 2)
        #expect(machine.lastError == nil)

        // Without a restart asked for, it is what it is: an error.
        provider.backend.eventHandler?(.stoppedWithError("QEMU stopped unexpectedly."))
        #expect(machine.state == .stopped)
        #expect(machine.lastError != nil)
        #expect(provider.backend.starts.count == 2)
    }

    @Test func aWindowsGuestOnTheGPUIsSharpOnlyAtTheSizeItStartedAt() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await makeRunningMachine(family: .windows)
        try machine.updateConfiguration { configuration in
            configuration.engine = .qemu
            configuration.display = DisplayConfiguration(widthInPixels: 2560, heightInPixels: 1560, pixelsPerInch: 144, adapter: .virtioGPU3D)
        }
        // Started again, at that size.
        await machine.forceStop()
        await machine.start()
        #expect(machine.startsAtDisplaySize)
        let send = provider.backend.eventHandler

        // On its way to its size the display shows the firmware's: nothing to say about that.
        send?(.displayResized(width: 1280, height: 800))
        send?(.displaySizeWanted(DisplayPixels(width: 2560, height: 1560, scale: 2)))
        #expect(machine.isDisplaySharp)

        send?(.displayResized(width: 2560, height: 1560))
        #expect(machine.hasStartingDisplaySize)
        #expect(machine.isDisplaySharp)

        // The window grew: the display is shown scaled until the guest starts at the window's size.
        send?(.displaySizeWanted(DisplayPixels(width: 3200, height: 1800, scale: 2)))
        #expect(!machine.isDisplaySharp)
        try machine.startAtWantedDisplaySize()
        #expect(machine.configuration.display.widthInPixels == 3200)
        #expect(machine.configuration.display.heightInPixels == 1800)
        #expect(machine.configuration.display.pixelsPerInch == 144)
        // Until it has started again, it is still at the old size, and still shown scaled.
        #expect(!machine.isDisplaySharp)

        // A guest that follows its window is never shown scaled.
        try machine.updateConfiguration { $0.display.automaticallyResizes = false }
        #expect(!machine.startsAtDisplaySize)
        #expect(machine.isDisplaySharp)
    }

    @Test func goesBackToRunningWhenTheGuestDoesNotShutDown() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await makeRunningMachine()
        machine.shutdownRequestTimeout = .milliseconds(50)

        await machine.shutDown()
        #expect(machine.state == .stopping)
        await wait(for: machine, toBe: .running)
        #expect(machine.state == .running)
        #expect(machine.lastError == nil)

        // It can be asked again, and a guest that does shut down ends up stopped.
        await machine.shutDown()
        #expect(machine.state == .stopping)
        provider.backend.eventHandler?(.guestDidStop)
        #expect(machine.state == .stopped)
    }

    @Test func anUnansweredRestartDoesNotRestartLater() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await makeRunningMachine()
        machine.shutdownRequestTimeout = .milliseconds(50)

        await machine.restart()
        await wait(for: machine, toBe: .running)
        #expect(provider.backend.starts.count == 1)

        // The guest shuts down on its own much later: that is not the restart that was asked for.
        provider.backend.eventHandler?(.guestDidStop)
        try await Task.sleep(for: .milliseconds(50))
        #expect(machine.state == .stopped)
        #expect(provider.backend.starts.count == 1)
    }

    @Test func aStoppedGuestIsNotRevivedByTheExpiredRequest() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await makeRunningMachine()
        machine.shutdownRequestTimeout = .milliseconds(50)

        await machine.shutDown()
        provider.backend.eventHandler?(.guestDidStop)
        try await Task.sleep(for: .milliseconds(150))
        #expect(machine.state == .stopped)
    }

    @Test func keepsAskingAGuestThatWasNotListeningYet() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await makeRunningMachine(family: .linux)
        // Other main-actor tests can delay the timer beyond a subsecond deadline.
        machine.shutdownRequestTimeout = .seconds(5)
        machine.shutdownRequestRepeatInterval = .milliseconds(30)

        await machine.shutDown()
        #expect(provider.backend.stopRequests == 1)
        for _ in 0..<100 where provider.backend.stopRequests < 3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(provider.backend.stopRequests >= 3)

        // Once the guest has gone, nobody asks any more.
        provider.backend.eventHandler?(.guestDidStop)
        let requests = provider.backend.stopRequests
        try await Task.sleep(for: .milliseconds(120))
        #expect(provider.backend.stopRequests == requests)
        #expect(machine.state == .stopped)
    }

    @Test func aGuestThatAsksOnItsScreenIsOnlyAskedOnce() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await makeRunningMachine(family: .macOS)
        machine.shutdownRequestTimeout = .milliseconds(200)
        machine.shutdownRequestRepeatInterval = .milliseconds(20)

        await machine.shutDown()
        await wait(for: machine, toBe: .running)
        #expect(provider.backend.stopRequests == 1)
    }

    @Test func macOSGuestsAskBeforeShuttingDown() {
        let mac = VMConfiguration(name: "Mac", os: GuestOS(family: .macOS), cpuCount: 4, memorySize: 8 << 30, disks: [])
        let linux = VMConfiguration(name: "Linux", os: GuestOS(family: .linux), cpuCount: 2, memorySize: 4 << 30, disks: [])
        #expect(mac.asksBeforeShuttingDown)
        #expect(!linux.asksBeforeShuttingDown)
    }
}

@Suite struct GuestProvisioningTests {
    @Test func acceptsOrdinaryAccountNames() {
        #expect(GuestProvisioning.problem(withUserName: "saeed") == nil)
        #expect(GuestProvisioning.problem(withUserName: "build-agent_2") == nil)
        #expect(GuestProvisioning.problem(withUserName: "j.appleseed") == nil)
    }

    @Test func rejectsNamesMacOSWouldRefuse() {
        #expect(GuestProvisioning.problem(withUserName: "") != nil)
        #expect(GuestProvisioning.problem(withUserName: "Saeed") != nil)
        #expect(GuestProvisioning.problem(withUserName: "2fast") != nil)
        #expect(GuestProvisioning.problem(withUserName: "with space") != nil)
        #expect(GuestProvisioning.problem(withUserName: "root") != nil)
        #expect(GuestProvisioning.problem(withUserName: String(repeating: "a", count: 33)) != nil)
    }
}

@MainActor
@Suite struct VMLibraryStagingTests {
    private func configuration(named name: String) -> VMConfiguration {
        VMConfiguration(name: name, os: GuestOS(family: .linux), cpuCount: 2, memorySize: 4 << 30, disks: [])
    }

    @Test func stagedBundlesJoinTheLibraryUnderTheMachineName() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "swiftvm-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VMLibrary(rootDirectory: root)
        library.load()

        let staged = try VMBundle.create(at: library.makeStagingBundleURL(), configuration: configuration(named: "Web Server"))
        // Not a machine yet, even if the library is reloaded while it is being put together.
        library.load()
        #expect(library.machines.isEmpty)

        let machine = try library.add(staged: staged)
        #expect(machine.bundle.url.lastPathComponent == "Web Server.swiftvm")
        #expect(machine.bundle.url.deletingLastPathComponent().path == library.machinesDirectory.standardizedFileURL.path)
        #expect(!FileManager.default.fileExists(atPath: staged.url.path))
        #expect(library.machines.map(\.name) == ["Web Server"])

        // A second machine with the same name gets its own bundle.
        let twin = try VMBundle.create(at: library.makeStagingBundleURL(), configuration: configuration(named: "Web Server"))
        #expect(try library.add(staged: twin).bundle.url.lastPathComponent == "Web Server 2.swiftvm")
    }

    @Test func leftoversOfUnfinishedCreationsAreRemoved() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "swiftvm-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VMLibrary(rootDirectory: root)
        library.load()
        let finished = try library.add(staged: VMBundle.create(at: library.makeStagingBundleURL(), configuration: configuration(named: "Done")))
        let abandoned = try VMBundle.create(at: library.makeStagingBundleURL(), configuration: configuration(named: "Half"))

        library.removeStagedBundles()
        library.load()
        #expect(!FileManager.default.fileExists(atPath: abandoned.url.path))
        #expect(FileManager.default.fileExists(atPath: finished.bundle.url.path))
        #expect(library.machines.map(\.name) == ["Done"])
    }
}
