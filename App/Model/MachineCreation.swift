import DiskTools
import Foundation
import Installers
import Observation
import QEMUEngine
import SSHIntegration
import VMCore
import VMNetworking
import VZEngine

/// A machine that is still being downloaded and prepared; shown in the menu bar panel with its progress.
@Observable
final class MachineCreation: Identifiable {
    let id = UUID()
    let name: String
    let os: GuestOS
    var status = "Preparing…"
    /// Progress of the current step, or `nil` when it can't be measured.
    var fraction: Double?
    /// Set when creation failed; the row stays until the user dismisses it.
    var errorMessage: String?
    @ObservationIgnored var task: Task<Void, Never>?
    /// Called once with the outcome, for callers that wait for creation to finish.
    @ObservationIgnored var onFinish: ((Result<VirtualMachine, any Error>) -> Void)?

    init(name: String, os: GuestOS) {
        self.name = name
        self.os = os
    }

    func update(_ status: String, fraction: Double? = nil) {
        self.status = status
        self.fraction = fraction
    }
}

/// Everything needed to create a Linux machine from a cloud image without running an installer.
struct LinuxQuickCreateRequest {
    var name: String
    var distribution: LinuxDistribution
    var cpuCount: Int
    var memorySize: UInt64
    var diskCapacity: UInt64
    var userName: String
    var fullName: String
    /// Empty means key-only login.
    var password: String
    var installsSSHKey: Bool
    var selectedSSHKey: SSHKeyManager.KeyPair? = nil
    var rosetta: Bool
    /// Let the guest run virtual machines of its own. See ``BootConfiguration/nestedVirtualization``.
    var nestedVirtualization = false
    /// Keep the machine's disk compressed from the start.
    var compressesDisk = false
    /// Draw with the Mac's GPU, on QEMU. Without Rosetta and without suspending: see
    /// ``DisplayConfiguration/acceleratesGraphics``.
    var acceleratesGraphics = false
    /// What to set the system up with on its first start, such as a desktop.
    var setupScripts: [SetupScript] = []
    /// The folder to keep the machine in. `nil` is the folder for new machines.
    var location: URL?
}

/// Everything needed to create an empty Linux machine that boots an installer ISO.
struct LinuxInstallerRequest {
    enum Media {
        case localFile(URL)
        case download(LinuxDistribution, LinuxDistribution.Installer)
    }

    var name: String
    var media: Media
    var cpuCount: Int
    var memorySize: UInt64
    var diskCapacity: UInt64
    /// Let the guest run virtual machines of its own. See ``BootConfiguration/nestedVirtualization``.
    var nestedVirtualization = false
    /// Keep the machine's disk compressed from the start.
    var compressesDisk = false
    /// Draw with the Mac's GPU, on QEMU.
    var acceleratesGraphics = false
    /// The folder to keep the machine in. `nil` is the folder for new machines.
    var location: URL?
}

/// Everything needed to install macOS from a restore image.
struct MacInstallRequest {
    var name: String
    /// The restore image to install. `nil` looks up the newest macOS this Mac can run and downloads it.
    var image: MacRestoreImage?
    var cpuCount: Int
    var memorySize: UInt64
    var diskCapacity: UInt64
    /// The account macOS creates on its first start. `nil` leaves setup to the guest's own assistant, as
    /// do images older than macOS 27.
    var account: GuestProvisioning?
    /// Add the host's SSH key to the account once the guest is up.
    var installsSSHKey: Bool
    var selectedSSHKey: SSHKeyManager.KeyPair? = nil
    /// The folder to keep the machine in. `nil` is the folder for new machines.
    var location: URL?

    func account(for image: MacRestoreImage) throws -> GuestProvisioning? {
        // The downloaded image can differ from the one requested. Never drop a selected key silently.
        let provisioned = image.supportsProvisioning ? account : nil
        if selectedSSHKey != nil, !installsSSHKey || provisioned?.enablesRemoteLogin != true {
            throw VMError.invalidConfiguration("An explicit SSH identity needs a macOS image that provisions an account with Remote Login.")
        }
        try provisioned?.validateForMacOS()
        return provisioned
    }
}

/// Everything needed to install Windows, from Microsoft's download or a disc of the user's, without
/// anyone sitting through its setup.
struct WindowsInstallRequest {
    enum Media: Equatable {
        /// Asks Microsoft for today's Windows 11 for Arm.
        case download
        /// A Windows installer disc image for Arm.
        case localFile(URL)
    }

    var name: String
    var media: Media
    var cpuCount: Int
    var memorySize: UInt64
    var diskCapacity: UInt64
    var userName: String
    var fullName: String
    var password: String
    /// Let this Mac's key sign in over SSH, once Windows has set SSH up.
    var installsSSHKey: Bool
    var selectedSSHKey: SSHKeyManager.KeyPair? = nil
    /// Keep the machine's disk compressed from the start.
    var compressesDisk = false
    /// Draw with this Mac's GPU, through the 3D display driver. Without it, Windows has a driver for a
    /// display only, which takes any size of window as it changes.
    var acceleratesGraphics = false
    /// The folder to keep the machine in. `nil` is the folder for new machines.
    var location: URL?
}

/// Everything needed to make a machine from a template.
struct TemplateCreateRequest {
    var name: String
    var template: VMTemplate
    /// `nil` is as many processors as the template has.
    var cpuCount: Int?
    /// `nil` is as much memory as the template has.
    var memorySize: UInt64?
    /// The size to grow the disk to. `nil` leaves it as large as the template's.
    var diskCapacity: UInt64?
    /// The folder to keep the machine in. `nil` is the folder for new machines.
    var location: URL?
}

extension AppModel {
    /// Starts creating a machine from a cloud image. `onReady` runs once it is in the library.
    @discardableResult
    func create(_ request: LinuxQuickCreateRequest, onReady: @escaping (VirtualMachine) -> Void = { _ in }) -> MachineCreation {
        let os = GuestOS(family: .linux, distribution: request.distribution.distribution, productName: request.distribution.name)
        return run(MachineCreation(name: request.name, os: os), onReady: onReady) { creation in
            try await self.performQuickCreate(request, os: os, creation: creation)
        }
    }

    /// Starts creating an empty machine with an installer ISO attached.
    @discardableResult
    func create(_ request: LinuxInstallerRequest, onReady: @escaping (VirtualMachine) -> Void = { _ in }) -> MachineCreation {
        var os = GuestOS(family: .linux)
        if case .download(let distribution, _) = request.media {
            os = GuestOS(family: .linux, distribution: distribution.distribution, productName: distribution.name)
        }
        return run(MachineCreation(name: request.name, os: os), onReady: onReady) { creation in
            try await self.performInstallerCreate(request, os: os, creation: creation)
        }
    }

    /// Starts installing macOS into a new machine.
    @discardableResult
    func create(_ request: MacInstallRequest, onReady: @escaping (VirtualMachine) -> Void = { _ in }) -> MachineCreation {
        let os = request.image?.guestOS ?? GuestOS(family: .macOS)
        return run(MachineCreation(name: request.name, os: os), onReady: onReady) { creation in
            try await self.performMacInstall(request, creation: creation)
        }
    }

    /// Starts installing Windows into a new machine.
    @discardableResult
    func create(_ request: WindowsInstallRequest, onReady: @escaping (VirtualMachine) -> Void = { _ in }) -> MachineCreation {
        let os = GuestOS(family: .windows, productName: "Windows 11")
        return run(MachineCreation(name: request.name, os: os), onReady: onReady) { creation in
            try await self.performWindowsInstall(request, os: os, creation: creation)
        }
    }

    /// Starts making a machine from a template.
    @discardableResult
    func create(_ request: TemplateCreateRequest, onReady: @escaping (VirtualMachine) -> Void = { _ in }) -> MachineCreation {
        run(MachineCreation(name: request.name, os: request.template.configuration.os), onReady: onReady) { creation in
            try await self.performTemplateCreate(request, creation: creation)
        }
    }

    func dismiss(_ creation: MachineCreation) {
        creation.task?.cancel()
        creations.removeAll { $0.id == creation.id }
    }

    // MARK: Steps

    private func run(
        _ creation: MachineCreation,
        onReady: @escaping (VirtualMachine) -> Void,
        operation: @escaping (MachineCreation) async throws -> VirtualMachine
    ) -> MachineCreation {
        creations.append(creation)
        creation.task = Task {
            do {
                let machine = try await operation(creation)
                creations.removeAll { $0.id == creation.id }
                creation.onFinish?(.success(machine))
                onReady(machine)
            } catch {
                let isCancellation = error is CancellationError || (error as? URLError)?.code == .cancelled
                if isCancellation {
                    creations.removeAll { $0.id == creation.id }
                } else {
                    creation.fraction = nil
                    creation.errorMessage = error.localizedDescription
                }
                creation.onFinish?(.failure(error))
            }
        }
        return creation
    }

    private func performQuickCreate(_ request: LinuxQuickCreateRequest, os: GuestOS, creation: MachineCreation) async throws -> VirtualMachine {
        guard let image = request.distribution.image(for: request.setupScripts) else {
            throw VMError.invalidConfiguration("\(request.distribution.name) has no ready-made image.")
        }
        try requireGraphicsAcceleration(request.acceleratesGraphics)
        // Rosetta is Apple's virtualization's, which a machine on QEMU doesn't run on.
        let rosetta = request.rosetta && !request.acceleratesGraphics
        try prepareLocation(request.location)
        let imageURL = try await download(image, named: request.distribution.name, creation: creation)
        try Task.checkCancellation()

        let alias = host.reserveAlias(for: request.name)
        defer { host.releaseAlias(alias) }
        let keyPair = request.installsSSHKey ? try request.selectedSSHKey ?? host.keyManager.preferredKeyPair() : nil
        let disk = request.compressesDisk
            ? DiskConfiguration(fileName: "disk.\(CompressedDisk.fileExtension)", capacity: request.diskCapacity, bus: .virtio, format: .compressed)
            : DiskConfiguration(fileName: "disk.img", capacity: request.diskCapacity, bus: .virtio, format: .raw)
        let interface = NetworkInterfaceConfiguration()
        let configuration = VMConfiguration(
            name: request.name,
            os: os,
            engine: request.acceleratesGraphics ? .qemu : nil,
            cpuCount: request.cpuCount,
            memorySize: request.memorySize,
            disks: [disk],
            display: DisplayConfiguration(acceleratesGraphics: request.acceleratesGraphics),
            networkInterfaces: [interface],
            clipboard: ClipboardConfiguration(isShared: !request.acceleratesGraphics),
            // Both are Apple's virtualization's, which a machine on QEMU doesn't run on.
            boot: BootConfiguration(rosetta: rosetta, nestedVirtualization: request.nestedVirtualization && !request.acceleratesGraphics),
            ssh: SSHConfiguration(alias: alias, user: request.userName, identityFile: keyPair?.privateKeyPath),
            installation: InstallationConfiguration(attachesSeedImage: true)
        )
        let seed = CloudInitSeed(
            hostName: alias,
            userName: request.userName,
            // Shared folders on QEMU show the Mac's owners as they are: the account is the Mac user's.
            userID: request.acceleratesGraphics ? Int(getuid()) : nil,
            fullName: request.fullName.isEmpty ? nil : request.fullName,
            password: request.password.isEmpty ? nil : request.password,
            authorizedKeys: keyPair.map { [$0.publicKey] } ?? [],
            macAddress: interface.macAddress,
            // QEMU has a device for each shared folder, which the agent mounts, and none for all of them.
            sharedFoldersTag: request.acceleratesGraphics ? nil : GuestIntegration.sharedFoldersTag,
            rosettaTag: rosetta ? GuestIntegration.rosettaTag : nil,
            setupScripts: request.setupScripts
        )

        creation.update("Preparing disk…", fraction: 0)
        let bundle = try VMBundle.create(at: host.library.makeStagingBundleURL(in: request.location), configuration: configuration)
        do {
            let diskURL = bundle.diskURL(for: disk)
            let progress = ProgressRelay { fraction in creation.fraction = fraction }
            // The image is unpacked as the plain disk it is. A compressed disk is made from that one,
            // which then goes again.
            let unpacked = request.compressesDisk ? bundle.url.appending(path: ".unpacked-disk.img") : diskURL
            try await Task.detached(priority: .userInitiated) {
                try LinuxImageInstaller.install(image: imageURL, to: unpacked, capacity: disk.capacity) { progress.report($0) }
                try seed.writeImage(to: bundle.seedImageURL)
            }.value
            try Task.checkCancellation()
            if request.compressesDisk {
                creation.update("Compressing disk…", fraction: 0)
                try await Task.detached(priority: .userInitiated) {
                    try DiskService.convertDisk(at: unpacked, format: .raw, to: diskURL, format: .compressed) { progress.report($0) }
                    // Not left to chance: it is as large as the image, and nobody would see it in the package.
                    try FileManager.default.removeItem(at: unpacked)
                }.value
                try Task.checkCancellation()
            }
            host.sshWriter.forgetHostKey(for: alias)
            return try addToLibrary(staged: bundle)
        } catch {
            host.library.discard(staged: bundle)
            throw error
        }
    }

    /// Stops a machine that is to draw with the Mac's GPU from being made where it can't start.
    private func requireGraphicsAcceleration(_ wanted: Bool) throws {
        guard wanted, host.qemuProvider?.canAccelerateGraphics != true else { return }
        throw VMError.invalidConfiguration("Graphics acceleration needs QEMU with OpenGL, which this copy of SwiftVM was built without.")
    }

    private func performInstallerCreate(_ request: LinuxInstallerRequest, os: GuestOS, creation: MachineCreation) async throws -> VirtualMachine {
        try requireGraphicsAcceleration(request.acceleratesGraphics)
        try prepareLocation(request.location)
        let mediaURL: URL
        switch request.media {
        case .localFile(let url):
            mediaURL = url
        case .download(let distribution, let installer):
            mediaURL = try await download(installer.image, named: "\(distribution.name) \(installer.name)", creation: creation)
        }
        try Task.checkCancellation()

        creation.update("Creating disk…")
        // QEMU reads no ASIF disk: a machine on it has a plain one.
        let disk = request.compressesDisk
            ? DiskConfiguration(fileName: "disk.\(CompressedDisk.fileExtension)", capacity: request.diskCapacity, bus: .virtio, format: .compressed)
            : request.acceleratesGraphics
            ? DiskConfiguration(fileName: "disk.img", capacity: request.diskCapacity, bus: .virtio, format: .raw)
            : DiskConfiguration(fileName: "disk.asif", capacity: request.diskCapacity, bus: .virtio, format: .asif)
        let configuration = VMConfiguration(
            name: request.name,
            os: os,
            engine: request.acceleratesGraphics ? .qemu : nil,
            cpuCount: request.cpuCount,
            memorySize: request.memorySize,
            disks: [disk],
            removableImages: [RemovableImage(url: mediaURL, readOnly: true)],
            display: DisplayConfiguration(acceleratesGraphics: request.acceleratesGraphics),
            networkInterfaces: [NetworkInterfaceConfiguration()],
            clipboard: ClipboardConfiguration(isShared: !request.acceleratesGraphics),
            boot: BootConfiguration(nestedVirtualization: request.nestedVirtualization && !request.acceleratesGraphics),
            ssh: SSHConfiguration(alias: host.uniqueAlias(for: request.name))
        )
        let bundle = try VMBundle.create(at: host.library.makeStagingBundleURL(in: request.location), configuration: configuration)
        do {
            try DiskService.createBlankDisk(at: bundle.diskURL(for: disk), capacity: disk.capacity, format: disk.format)
            return try addToLibrary(staged: bundle)
        } catch {
            host.library.discard(staged: bundle)
            throw error
        }
    }

    private func performMacInstall(_ request: MacInstallRequest, creation: MachineCreation) async throws -> VirtualMachine {
        try prepareLocation(request.location)
        var image: MacRestoreImage
        if let requested = request.image {
            image = requested
        } else {
            creation.update("Checking for the latest macOS…")
            image = try await MacRestoreImage.latestSupported()
        }
        if image.isRemote {
            let file = try await download(RemoteImage(url: image.url), named: image.productName, creation: creation)
            try Task.checkCancellation()
            creation.update("Checking \(image.productName)…")
            // From here on, go by what the downloaded file says about itself.
            do {
                image = try await MacRestoreImage.load(from: file)
            } catch {
                // Nothing checks an image against a published checksum, so a damaged one would otherwise
                // sit in the cache and fail the same way every time.
                try? FileManager.default.removeItem(at: file)
                throw VMError.invalidConfiguration(
                    "The downloaded restore image is damaged and was removed (\(error.localizedDescription)) Try again to download it anew."
                )
            }
        }
        guard let requirements = image.requirements else {
            throw MacOSInstaller.InstallError.unsupportedImage(image.productName)
        }
        try Task.checkCancellation()

        let alias = host.reserveAlias(for: request.name)
        defer { host.releaseAlias(alias) }
        let account = try request.account(for: image)
        let keyPair = request.installsSSHKey && account?.enablesRemoteLogin == true ? try request.selectedSSHKey ?? host.keyManager.preferredKeyPair() : nil
        let disk = DiskConfiguration(fileName: "disk.asif", capacity: request.diskCapacity, bus: .virtio, format: .asif)
        let configuration = VMConfiguration(
            name: request.name,
            os: image.guestOS,
            cpuCount: max(request.cpuCount, requirements.minimumCPUCount),
            memorySize: max(request.memorySize, requirements.minimumMemorySize),
            disks: [disk],
            display: .macOS,
            networkInterfaces: [NetworkInterfaceConfiguration()],
            ssh: SSHConfiguration(alias: alias, user: account?.userName ?? "", identityFile: keyPair?.privateKeyPath)
        )

        creation.update("Creating disk…")
        let bundle = try VMBundle.create(at: host.library.makeStagingBundleURL(in: request.location), configuration: configuration)
        do {
            try MacOSInstaller.prepare(bundle, for: requirements)
            try DiskService.createBlankDisk(at: bundle.diskURL(for: disk), capacity: disk.capacity, format: disk.format)
            creation.update("Installing \(image.productName)…", fraction: 0)
            try await MacOSInstaller.install(image, into: bundle, configuration: configuration) { fraction in
                creation.fraction = fraction
            }
            host.sshWriter.forgetHostKey(for: alias)
            let machine = try addToLibrary(staged: bundle)
            machine.pendingProvisioning = account
            if let account, let keyPair {
                finishSetup(of: machine, account: account, keyPair: keyPair)
            }
            return machine
        } catch {
            host.library.discard(staged: bundle)
            throw error
        }
    }

    private func performWindowsInstall(_ request: WindowsInstallRequest, os: GuestOS, creation: MachineCreation) async throws -> VirtualMachine {
        guard host.qemuProvider?.isAvailable == true else { throw QEMUError.notInstalled }
        try prepareLocation(request.location)
        if let problem = WindowsSetup.problem(withUserName: request.userName) ?? WindowsSetup.problem(withPassword: request.password) {
            throw VMError.invalidConfiguration(problem)
        }

        let installer: URL
        switch request.media {
        case .localFile(let url):
            installer = url
        case .download:
            creation.update("Asking Microsoft for Windows…")
            let release = try await WindowsDownloads.latest()
            installer = try await download(release.image, named: "Windows 11", creation: creation)
        }
        try Task.checkCancellation()
        creation.update("Checking the Windows installer…")
        let language = try await Task.detached(priority: .userInitiated) { try WindowsInstaller.inspect(installer) }.value
        let drivers = try await download(WindowsDownloads.drivers, named: "drivers for Windows", creation: creation)
        try Task.checkCancellation()

        let alias = host.reserveAlias(for: request.name)
        defer { host.releaseAlias(alias) }
        let keyPair = request.installsSSHKey ? try request.selectedSSHKey ?? host.keyManager.preferredKeyPair() : nil
        // NVMe, which Windows Setup has a driver for. Windows doesn't read Apple's sparse format.
        let disk = request.compressesDisk
            ? DiskConfiguration(fileName: "disk.\(CompressedDisk.fileExtension)", capacity: request.diskCapacity, bus: .nvme, format: .compressed)
            : DiskConfiguration(fileName: "disk.img", capacity: request.diskCapacity, bus: .nvme, format: .raw)
        let installerDisc = RemovableImage(url: installer, readOnly: true)
        let driversDisc = RemovableImage(url: drivers, readOnly: true)
        let configuration = VMConfiguration(
            name: request.name,
            os: os,
            cpuCount: request.cpuCount,
            memorySize: request.memorySize,
            disks: [disk],
            removableImages: [installerDisc, driversDisc],
            // A machine with the 3D driver keeps the size it starts at: one whose window fits this screen.
            display: SharpDisplay.configuration(startingAt: SharpDisplay.startingSize()),
            networkInterfaces: [NetworkInterfaceConfiguration()],
            ssh: SSHConfiguration(alias: alias, user: request.userName, identityFile: keyPair?.privateKeyPath),
            installation: InstallationConfiguration(attachesSeedImage: true, setupMedia: [installerDisc.id, driversDisc.id])
        )
        let fullName = request.fullName.trimmingCharacters(in: .whitespaces)
        let setup = WindowsSetup(
            computerName: WindowsSetup.computerName(from: alias), userName: request.userName,
            fullName: fullName.isEmpty ? nil : fullName, password: request.password, language: language,
            authorizedKeys: keyPair.map { [$0.publicKey] } ?? [],
            acceleratesGraphics: request.acceleratesGraphics && host.qemuProvider?.canAccelerateWindowsGraphics == true
        )

        creation.update("Creating disk…")
        let bundle = try VMBundle.create(at: host.library.makeStagingBundleURL(in: request.location), configuration: configuration)
        do {
            try DiskService.createBlankDisk(at: bundle.diskURL(for: disk), capacity: disk.capacity, format: disk.format)
            try await Task.detached(priority: .userInitiated) { try setup.writeDisc(to: bundle.seedImageURL) }.value
            host.sshWriter.forgetHostKey(for: alias)
            return try addToLibrary(staged: bundle)
        } catch {
            host.library.discard(staged: bundle)
            throw error
        }
    }

    private func performTemplateCreate(_ request: TemplateCreateRequest, creation: MachineCreation) async throws -> VirtualMachine {
        try prepareLocation(request.location)
        let template = request.template
        guard let source = host.templates.bundle(of: template), FileManager.default.fileExists(atPath: source.url.path) else {
            throw VMError.invalidConfiguration("The template “\(template.name)” isn't there any more.")
        }
        let alias = host.reserveAlias(for: request.name)
        defer { host.releaseAlias(alias) }
        let configuration = template.machineConfiguration(
            name: request.name, sshAlias: alias, cpuCount: request.cpuCount,
            memorySize: request.memorySize, diskCapacity: request.diskCapacity
        )
        // On the disk the template is on this is over at once. To another one its disks are copied.
        creation.update("Copying “\(template.name)”…")
        let progress = ProgressRelay { fraction in creation.fraction = fraction }
        return try await host.templates.whileUsing(template) {
            try await makeCopy(
                of: source, configuration: configuration, in: request.location, growingDiskTo: request.diskCapacity
            ) { progress.report($0) }
        }
    }

    /// Makes sure the machine can be kept where it is meant to go, before anything is downloaded for it:
    /// a folder on a disk that isn't connected is better heard of now than in half an hour.
    private func prepareLocation(_ location: URL?) throws {
        try host.library.prepareFolder(location ?? host.library.machinesDirectory)
    }

    /// Moves a finished bundle into the library and gives its network interface a free address.
    ///
    /// The address is picked here rather than when creation starts: creations run side by side, and two of
    /// them must not end up with the same one.
    func addToLibrary(staged bundle: VMBundle) throws -> VirtualMachine {
        var configuration = try bundle.loadConfiguration()
        if let index = configuration.networkInterfaces.firstIndex(where: { $0.usesSharedNetwork && $0.ipv4Address == nil }) {
            configuration.networkInterfaces[index].ipv4Address = host.allocateAddress()?.description
            try bundle.save(configuration)
        }
        return try host.library.add(staged: bundle)
    }

    /// Finishes setting up a macOS guest over SSH once its first start has created the account: adds the
    /// host's SSH key and installs the guest tools, through which the guest then gets the host's time zone.
    ///
    /// macOS turns on Remote Login for password sign-in only, so the key is installed by signing in once
    /// with the password as soon as the guest answers. Installing the guest tools takes the password
    /// too, for `sudo`. It stays in memory until then, and nowhere else.
    private func finishSetup(of machine: VirtualMachine, account: GuestProvisioning, keyPair: SSHKeyManager.KeyPair) {
        machinesBeingSetUp.insert(machine.id)
        Task {
            defer { machinesBeingSetUp.remove(machine.id) }
            // The first start may be a while off if the machine isn't started right away.
            while !machine.configuration.installation.isProvisioned {
                guard host.library.machine(id: machine.id) != nil else { return }
                try? await Task.sleep(for: .seconds(1))
            }

            let alias = machine.configuration.ssh.alias
            let configURL = host.sshWriter.generatedConfigURL
            let deadline = ContinuousClock.now + .seconds(600)
            while machine.state.isActive, ContinuousClock.now < deadline {
                if let address = host.address(for: machine).flatMap(IPv4Address.init),
                   await Reachability.canConnect(to: address, port: machine.configuration.ssh.port) {
                    // Refused sign-ins are expected until the guest has finished creating the account.
                    let isInstalled = await Task.detached {
                        (try? SSHKeyInstaller.install(
                            publicKey: keyPair.publicKey, on: alias, configURL: configURL, password: account.password
                        )) != nil
                    }.value
                    if isInstalled {
                        await installGuestTools(afterSetupOf: machine, password: account.password)
                        return
                    }
                }
                try? await Task.sleep(for: .seconds(3))
            }
            // A machine that was stopped before it finished setting up has nothing to report.
            guard machine.state.isActive else { return }
            machine.lastError = VMErrorInfo(
                title: "Couldn't add your SSH key to “\(machine.name)”",
                message: "The virtual machine didn't accept an SSH sign-in in time. You can still connect with the account's password."
            )
        }
    }

    /// Installs the guest tools in a macOS guest whose key has just been installed, with the password the
    /// app still holds from creating it. Nothing here is worth failing the setup over: a guest that ends
    /// up without the tools works as macOS guests did before there were any, and says so.
    private func installGuestTools(afterSetupOf machine: VirtualMachine, password: String) async {
        do {
            try await installGuestTools(on: machine, password: password)
            // From here on the machine sees to the rest by itself, through the agent.
        } catch {
            automationSetupProblems[machine.id] = "The guest tools couldn't be installed: \(error.localizedDescription) `swiftvm install-tools \(machine.configuration.ssh.alias) --password <password>` tries again."
            await setTimeZoneWithoutGuestTools(of: machine, password: password, after: error)
            return
        }
        // Knowing what is on the guest's screen needs macOS to let the guest tools read it. Only now
        // does the app still have the password for that.
        do {
            try await allowAutomation(on: machine, password: password, sessionPatience: .seconds(120))
        } catch {
            guard machine.state.isActive else { return }
            automationSetupProblems[machine.id] = "\(error.localizedDescription) `swiftvm control \(machine.configuration.ssh.alias) allow --password <password>` tries again."
            machine.notice = VMErrorInfo(
                title: "“\(machine.name)” doesn't let the guest tools read its desktop yet",
                message: "\(error.localizedDescription)\n\n`swiftvm control \(machine.configuration.ssh.alias) allow --password <password>` tries again."
            )
        }
        // Installing the tools and discovering bundled extensions can leave persistent banners over
        // the desktop. Clear those once, while setup still owns the screen. A cleanup failure must
        // not undo successful setup or replace a more useful permission error.
        guard machine.state == .running else { return }
        _ = try? await machine.collect(MacGuestAgent.dismissSetupNotifications, patience: 20)
    }

    /// Sets the time zone of a macOS guest whose guest tools couldn't be installed, and says why they weren't.
    private func setTimeZoneWithoutGuestTools(of machine: VirtualMachine, password: String, after error: any Error) async {
        guard machine.state.isActive else { return }
        // Nobody was asked where this Mac is, so the guest would stay on Pacific time. Without the
        // agent the time zone is set the way it was before there was one.
        let alias = machine.configuration.ssh.alias
        let configURL = host.sshWriter.generatedConfigURL
        let isSet = await Task.detached {
            (try? GuestTimeZone.set(on: alias, configURL: configURL, password: password)) != nil
        }.value
        if isSet {
            try? machine.updateConfiguration { $0.installation.hasHostTimeZone = true }
        }
        var reason = error.localizedDescription
        if let failure = error as? ProcessRunner.Failure, let complaint = LinuxGuestAgent.installerComplaint(in: failure) {
            reason = Self.sentence(complaint)
        }
        machine.notice = VMErrorInfo(
            title: "The guest tools couldn't be installed in “\(machine.name)”",
            message: "\(reason)\n\nThe virtual machine works without them, but it asks on its screen before it shuts down and doesn't share the clipboard. Install Guest Tools… in the machine's menu tries again."
        )
    }

    private func download(_ image: RemoteImage, named name: String, creation: MachineCreation) async throws -> URL {
        if image.latestRelease != nil { creation.update("Checking for the latest \(name) image…") }
        let image = try await host.downloader.resolve(image)
        let isCached = host.downloader.isCached(image)
        creation.update(isCached ? "Preparing…" : "Downloading \(name)…", fraction: isCached ? nil : 0)
        let progress = ProgressRelay { fraction in creation.fraction = fraction }
        let url = try await host.downloader.fetch(image) { update in
            if let fraction = update.fraction {
                progress.report(fraction)
            }
        }
        return url
    }
}

/// Forwards progress from a background thread to the main actor, at most a few times per second.
private nonisolated final class ProgressRelay: @unchecked Sendable {
    private let handler: @MainActor (Double) -> Void
    private let lock = NSLock()
    private var lastReport = Date.distantPast

    init(handler: @escaping @MainActor (Double) -> Void) {
        self.handler = handler
    }

    func report(_ fraction: Double) {
        let now = Date()
        let shouldReport = lock.withLock {
            guard fraction >= 1 || now.timeIntervalSince(lastReport) > 0.1 else { return false }
            lastReport = now
            return true
        }
        guard shouldReport else { return }
        Task { @MainActor in handler(fraction) }
    }
}
