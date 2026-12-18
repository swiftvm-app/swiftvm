import AppKit
import SSHIntegration
import SwiftVMProtocol
import Testing
import VMControl
import VMCore
@testable import VMDaemon

@MainActor
private final class ClientBackend: VMBackendProvider, VMBackend {
    var eventHandler: (@MainActor (VMBackendEvent) -> Void)?
    let displayView = NSView()
    let canRequestStop = true
    var canSaveState = true
    var duringStart: (() async -> Void)?
    var duringSave: (() async -> Void)?
    var startedInRecovery = false
    var capturesSystemKeys: Bool?

    func makeBackend(for machine: VirtualMachine, console: SerialConsole.GuestEnd, ownership: PackageOwnership) async throws -> any VMBackend {
        await duringStart?()
        return self
    }
    func backendDidStop(for machine: VirtualMachine) {}
    func start(options: VMStartOptions) async throws { startedInRecovery = options.startsInRecovery }
    func requestStop() throws {}
    func stop() async throws {}
    func pause() async throws {}
    func resume() async throws {}
    func saveState(to url: URL) async throws {
        try Data("memory".utf8).write(to: url)
        await duringSave?()
    }
    func setNetworkInterface(_ id: UUID, connected: Bool) throws {}
    func setSharedFolders(_ folders: [SharedFolder]) throws {}
    func attachRemovableImage(_ image: RemovableImage) async throws {}
    func detachRemovableImage(_ id: UUID) async throws {}
    func attachUSBDevice(_ device: USBDevice) async throws {}
    func setCapturesSystemKeys(_ captures: Bool) { capturesSystemKeys = captures }
    func connectToGuest(port: UInt32) async throws -> FileHandle { throw POSIXError(.ECONNRESET) }
    func invalidate() {}
}

@MainActor
@Suite(.timeLimit(.minutes(1))) struct ClientActionTests {
    let directory = URL(fileURLWithPath: "/tmp/swiftvm-\(UUID().uuidString)", isDirectory: true)
    let host: MachineHost
    private let backend = ClientBackend()

    init() throws {
        host = try MachineHost(
            qemuInstallation: nil, guestAgentProgram: nil,
            ownership: LibraryOwnership(socketURL: directory.appending(path: "control.sock")), defaultsDomain: nil,
            sshWriter: SSHConfigWriter(generatedConfigURL: directory.appending(path: "ssh_config"),
                                       userConfigURL: directory.appending(path: ".ssh/config")),
            scriptsDirectory: directory.appending(path: "Scripts")
        )
        host.library.backendProvider = backend
    }

    func send(_ request: ControlRequest) async throws -> ControlResponse {
        let wire = try JSONEncoder().encode(request)
        let reply = await host.handle(try JSONDecoder().decode(ControlRequest.self, from: wire))
        return try JSONDecoder().decode(ControlResponse.self, from: JSONEncoder().encode(reply))
    }

    private func add(_ family: GuestFamily) async throws -> VirtualMachine {
        let configuration = VMConfiguration(
            name: family.displayName, os: GuestOS(family: family), cpuCount: 2, memorySize: 2 << 30,
            disks: [], networkInterfaces: [.init()], ssh: .init(user: "username")
        )
        let bundle = try VMBundle.create(at: directory.appending(path: "\(family.rawValue).swiftvm"), configuration: configuration)
        if family == .macOS { try Data("aux".utf8).write(to: bundle.auxiliaryStorageURL) }
        let added = try await send(.init(command: .addMachine, location: bundle.url.path))
        try #require(added.machines.first?.id == configuration.id)
        return try #require(host.library.machine(id: configuration.id))
    }

    @Test func helloReportsTheHostRangeEvenToANewerClient() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(try await !send(.init(command: .hello, name: "SwiftVM")).ok)
        #expect(try await !send(.hello(name: " ")).ok)
        var request = ControlRequest.hello(name: "SwiftVM")
        request.protocolVersion = ProtocolHello.currentVersion + 1
        let reply = try await send(request)
        let hello = try #require(reply.hello)
        #expect(reply.ok && !hello.programVersion.isEmpty)
        #expect(hello.offers("subscribe") && hello.offers("configure"))
        #expect(hello.offers("interactive"))
        #expect(!hello.offers("display"))
        #expect(try await send(.init(command: .list)).ok)
    }

    @Test func settingsKeepTheSSHIdentityAndApplyOnlyLiveEditsWhileRunning() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await add(.linux)
        let id = machine.id.uuidString
        try machine.updateConfiguration { $0.ssh.identityFile = "/keys/private" }
        var changes = ControlRequest.ConfigurationChanges()
        changes.name = " Work "
        changes.sshAlias = "My Work"
        changes.sshPort = 2222
        changes.macAddress = "02:01:02:03:04:05"
        changes.secureBoot = true
        try #require(try await send(.init(command: .configure, machine: id, changes: changes)).ok)
        let saved = try machine.bundle.loadConfiguration()
        #expect(saved.name == "Work")
        #expect(saved.ssh.alias == "my-work")
        #expect(saved.ssh.port == 2222)
        #expect(saved.ssh.identityFile == "/keys/private")
        #expect(saved.networkInterfaces.first?.macAddress == changes.macAddress)
        #expect(saved.boot.secureBoot)
        let other = try await add(.macOS)
        var conflict = ControlRequest.ConfigurationChanges()
        conflict.sshAlias = "my-work"
        #expect(try await !send(.init(command: .configure, machine: other.id.uuidString, changes: conflict)).ok)
        await machine.start()
        try #require(machine.state == .running)
        changes.memoryGigabytes = 1
        #expect(try await !send(.init(command: .configure, machine: id, changes: changes)).ok)
        #expect(machine.configuration == saved)
        var live = ControlRequest.ConfigurationChanges()
        live.capturesSystemKeys = !saved.keyboard.capturesSystemKeys
        live.outputEnabled = !saved.audio.outputEnabled
        try #require(try await send(.init(command: .configure, machine: id, changes: live)).ok)
        #expect(backend.capturesSystemKeys == live.capturesSystemKeys)
        #expect(try machine.bundle.loadConfiguration().audio.outputEnabled == live.outputEnabled)
        await machine.forceStop()
    }

    @Test func rejectedNetworkEditLeavesAliasesAndHostKeysAlone() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await add(.linux)
        try machine.updateConfiguration { $0.ssh.alias = "before" }
        let keys = Data("before key1\nafter key2\n".utf8)
        try keys.write(to: host.sshWriter.knownHostsURL)
        var edit = ControlRequest.ConfigurationChanges()
        edit.sshAlias = "after"
        edit.macAddress = "01:11:22:33:44:55"
        #expect(try await !send(.init(command: .configure, machine: machine.id.uuidString, changes: edit)).ok)
        #expect(try machine.bundle.loadConfiguration().ssh.alias == "before")
        #expect(try Data(contentsOf: host.sshWriter.knownHostsURL) == keys)
    }

    @Test func suspendAndQuitRechecksTheCurrentGuestsBeforeStoppingAny() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await add(.macOS)
        await machine.start()
        try #require(machine.canSuspend)
        let other = try await add(.windows)
        let graphics = ClientBackend()
        graphics.canSaveState = false
        host.library.backendProvider = graphics
        await other.start()
        try #require(other.state == .running && !other.canSuspend)
        #expect(try await !send(.init(command: .quitDecision, decision: .suspend)).ok)
        #expect(machine.state == .running && other.state == .running)
        await machine.forceStop()
        await other.forceStop()
    }

    @Test func signalForcesAStopWhenSuspendAndQuitStalls() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await add(.macOS)
        await machine.start()
        backend.duringSave = { [host] in
            #expect(host.beginSignalShutdown(forceAt: .now()))
            #expect(!host.beginSignalShutdown(forceAt: .now()))
            #expect(await host.waitForState(of: machine, timeout: .seconds(5), where: { $0 == .stopped }))
            #expect(!FileManager.default.fileExists(atPath: machine.bundle.savedStateURL.path))
        }
        defer { backend.duringSave = nil }
        try await host.applyQuitDecision(.suspend)
        #expect(machine.state == .stopped)
        #expect(!host.library.allowsStarting)
    }

    @Test func quitCannotPromiseToStopAGuestWhileItsBackendIsBeingMade() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await add(.macOS)
        backend.duringStart = { [host] in
            let reply = await host.handle(.init(command: .quitDecision, decision: .shutDown))
            #expect(!reply.ok)
        }
        await machine.start()
        #expect(machine.state == .running)
        await machine.forceStop()
    }

    @Test func sharingKeepsExistingPermissionsAndEditsOnlyTheSelectedFolder() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await add(.linux)
        let id = machine.id.uuidString
        let folder = directory.appending(path: "Projects", directoryHint: .isDirectory)
        let other = directory.appending(path: "Work", directoryHint: .isDirectory)
        for url in [folder, other] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        }
        var changes: [[Bool]] = []
        machine.onConfigurationChange = { changes.append($0.configuration.sharedFolders.map(\.readOnly)) }
        let share = ControlRequest(command: .share, machine: id, folders: [.init(path: folder.path, readOnly: true)])
        #expect(try await send(share).ok)
        let original = try #require(machine.configuration.sharedFolders.first)
        // Selecting Projects again alongside a writable folder must not grant write access to it.
        let additions = [folder, other].map { ControlRequest.ShareParameters(path: $0.path) }
        #expect(try await send(.init(command: .share, machine: id, folders: additions)).ok)
        #expect(changes == [[true], [true, false]])
        #expect(try machine.bundle.loadConfiguration().sharedFolders.map(\.readOnly) == [true, false])
        #expect(machine.configuration.sharedFolders.first == original)
        try FileManager.default.removeItem(at: folder)
        #expect(try await send(share).ok)
        #expect(try await send(.init(command: .share, machine: id, isOn: false, itemID: original.id)).ok)
        #expect(machine.configuration.sharedFolders.first?.readOnly == false)
        #expect(try await send(.init(command: .unshare, machine: id, itemID: UUID())).ok)
        #expect(machine.configuration.sharedFolders.first?.id == original.id)
    }

    @Test func streamEditsKeepUnseenErrorsAndNeverFallBackToNames() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await add(.linux)
        let stale = UUID().uuidString
        try machine.updateConfiguration { $0.name = stale }
        let error = VMErrorInfo(title: "Earlier", message: "Disk missing.")
        machine.lastError = error
        #expect(try await !send(.init(command: .delete, machine: stale, interactive: true, deletePermanently: false)).ok)
        #expect(try await send(.init(command: .unplug, machine: machine.id.uuidString, interactive: true)).ok)
        #expect(machine.configuration.networkInterfaces.first?.isConnected == false)
        #expect(machine.lastError == error)
        #expect(try await send(.init(command: .info, machine: stale)).machines.first?.id == machine.id)
    }

    @Test func snapshotDeviceNumbersNeverSelectAnotherDevicesSerialNumber() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await add(.linux)
        let id = machine.id.uuidString
        host.usb.availability = .available
        let device = USBDevice(id: 123, vendorID: 1, productID: 2, serialNumber: "456")
        host.usb.deviceDidConnect(device)
        await machine.start()
        #expect(try await !send(.init(command: .usbAttach, machine: id, usbDevice: "456", interactive: true)).ok)
        #expect(machine.usbDevices.isEmpty)
        #expect(try await send(.init(command: .usbAttach, machine: id, usbDevice: "123", interactive: true)).ok)
        #expect(try await !send(.init(command: .usbDetach, machine: id, usbDevice: "456", interactive: true)).ok)
        #expect(machine.usbDevices == [device])
        await machine.forceStop()
    }

    @Test func snapshotDeletionNeedsTheConfirmedMode() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await add(.linux)
        let id = machine.id.uuidString
        try host.settings.setDeletesMachinesPermanently(true)
        #expect(try await !send(.init(command: .delete, machine: id, interactive: true)).ok)
        #expect(try await !send(.init(command: .delete, machine: id, interactive: true, deletePermanently: false)).ok)
        #expect(host.library.machine(id: machine.id) === machine)
        #expect(try await send(.init(command: .delete, machine: id, interactive: true, deletePermanently: true)).ok)
        #expect(host.library.machine(id: machine.id) == nil)
    }

    @Test func onlyTheMessageAndCreationSeenByTheClientAreDismissed() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await add(.linux)
        machine.notice = .init(title: "Notice", message: "Earlier")
        machine.lastError = .init(title: "Error", message: "Later")
        let dismiss = ControlRequest(command: .dismissMessage, machine: machine.id.uuidString, messageID: machine.notice?.id)
        #expect(try await send(dismiss).ok)
        #expect(machine.message?.message == "Later")
        #expect(try await send(.init(command: .dismissMessage, machine: machine.id.uuidString, messageID: machine.lastError?.id)).ok)
        #expect(machine.message?.message == "Earlier")
        let creation = MachineCreation(name: machine.name, os: machine.configuration.os)
        host.creations = [creation]
        #expect(try await send(.init(command: .dismissCreation, creationID: creation.id)).ok)
        #expect(host.creations.isEmpty)
        #expect(host.library.machine(id: machine.id) === machine)
    }

    @Test func recoveryAndQuitLeaveTheDaemonAvailable() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await add(.macOS)
        try #require(try await send(.init(command: .startRecovery, machine: machine.id.uuidString)).ok)
        #expect(backend.startedInRecovery)
        #expect(try await send(.init(command: .quitDecision, decision: .leaveRunning)).ok)
        #expect(machine.state == .running)
        #expect(try await send(.init(command: .quitDecision, decision: .suspend)).ok)
        #expect(machine.state == .suspended)
        #expect(host.library.allowsStarting)
        try #require(try await send(.init(command: .start, machine: machine.id.uuidString)).ok)
        #expect(try await send(.init(command: .quitDecision, decision: .shutDown)).ok)
        #expect(machine.state == .stopped)
        #expect(try await send(.init(command: .list)).ok)
    }

    @Test func powerButtonConfirmationLastsUntilShutdownOrExpiry() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await add(.macOS)
        await machine.start()
        try #require(machine.configuration.asksBeforeShuttingDown)
        #expect(host.snapshot(of: machine).shutdownConfirmation == nil)
        machine.shutdownRequestTimeout = .milliseconds(100)
        let restart = ControlRequest(command: .restart, machine: machine.id.uuidString, interactive: true)
        try #require(try await send(restart).ok)
        let first = try #require(host.snapshot(of: machine).shutdownConfirmation)
        #expect(first.interactive)
        try #require(await host.waitForState(of: machine, timeout: .seconds(5), where: { $0 == .running }))
        #expect(host.snapshot(of: machine).shutdownConfirmation == nil)

        machine.shutdownRequestTimeout = .seconds(30)
        let stop = ControlRequest(command: .stop, machine: machine.id.uuidString, interactive: true)
        try #require(try await send(stop).ok)
        #expect(machine.state == .stopping)
        let data = try JSONEncoder().encode(host.snapshot(of: machine))
        let snapshot = try JSONDecoder().decode(MachineSnapshot.self, from: data)
        let second = try #require(snapshot.shutdownConfirmation)
        #expect(second.interactive)
        #expect(second.id != first.id)
        backend.eventHandler?(.guestDidStop)
        #expect(host.snapshot(of: machine).shutdownConfirmation == nil)

        await machine.start()
        #expect(await host.shutDown(machine) == .powerButton)
        #expect(host.snapshot(of: machine).shutdownConfirmation?.interactive == false)
        await machine.forceStop()
        #expect(host.snapshot(of: machine).shutdownConfirmation == nil)
    }

    @Test func theDaemonCannotQuitBetweenRunsOfARestartingGuest() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await add(.linux)
        await machine.start()
        backend.eventHandler?(.guestDidRestart)
        try #require(machine.state == .stopped && machine.isRestartPending)
        #expect(host.quitUnattended(cancellingCreations: false) != nil)
        #expect(host.library.allowsStarting)
        try #require(await host.waitForState(of: machine, timeout: .seconds(5), where: { $0 == .running }))
        await machine.forceStop()
    }

    @Test func restartSavesTheDisplaySizeRequestedByTheWindow() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await add(.windows)
        try machine.updateConfiguration { $0.display.adapter = .virtioGPU3D }
        await machine.start()
        backend.eventHandler?(.displaySizeWanted(.init(width: 2560, height: 1600, scale: 2)))
        try #require(try await send(.init(command: .restartAtWindowSize, machine: machine.id.uuidString)).ok)
        let saved = try machine.bundle.loadConfiguration().display
        #expect(saved.widthInPixels == 2560)
        #expect(saved.heightInPixels == 1600)
        #expect(machine.isRestartPending)
        await machine.forceStop()
    }

    @Test func cancelTargetsOnlyTheRequestedWork() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await add(.linux)
        let move = Task<Void, any Error> {}
        let conversion = Task<Void, any Error> {}
        host.moves[machine.id] = move
        host.conversions[machine.id] = conversion
        #expect(try await send(.init(command: .cancelMove, machine: machine.id.uuidString)).ok)
        #expect(move.isCancelled)
        #expect(!conversion.isCancelled)
    }

    @Test func toolsOfferTheDiscWhenThereIsNoWayToSignIn() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await add(.linux)
        await machine.start()
        try #require(try await send(.init(command: .installToolsAutomatically, machine: machine.id.uuidString)).ok)
        let deadline = ContinuousClock.now + .seconds(10)
        while machine.message == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(machine.notice?.copyableText == host.guestToolsInstallCommand(for: machine))
        #expect(machine.configuration.removableImages.count == 1)
        await machine.forceStop()
    }

    @Test func hostSettingsAndResetsReachTheSameStores() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let downloads = directory.appending(path: "ISOs")
        #expect(try await send(.init(command: .setDownloadsDirectory, location: downloads.path)).ok)
        #expect(host.downloader.cacheDirectory.path == downloads.path)
        #expect(try await send(.init(command: .setDownloadsDirectory)).ok)
        #expect(host.isUsingDefaultDownloadsDirectory)
        #expect(try await send(.init(command: .setSSHInclude, isOn: true)).ok)
        #expect(host.sshWriter.isIncludeInstalled)
        #expect(try await send(.init(command: .setPrefersDXMT, isOn: true)).ok)
        #expect(host.settings.prefersDXMT)
        #expect(try await !send(.init(command: .installRosetta)).ok)
    }
}
