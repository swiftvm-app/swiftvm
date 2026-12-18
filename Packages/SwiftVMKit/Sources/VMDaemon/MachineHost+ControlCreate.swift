import Foundation
import Installers
import QEMUEngine
import SSHIntegration
import SwiftVMProtocol
import VMCore
import VZEngine
import Virtualization

extension MachineHost {
    private func selectedSSHKey(for parameters: ControlRequest.CreateParameters) async throws -> SSHKeyManager.KeyPair? {
        guard parameters.hasExplicitSSHIdentity else { return nil }
        let root = library.rootDirectory
        // Both paths wait for ssh-keygen, even when reusing an existing key.
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [path = parameters.sshIdentityPath] in
                continuation.resume(with: Result {
                    if let path {
                        return try SSHKeyManager.selectedKeyPair(at: URL(fileURLWithPath: path, isDirectory: false))
                    }
                    return try SSHKeyManager.managedKeyPair(in: root.appending(path: "SSH Identity", directoryHint: .isDirectory))
                })
            }
        }
    }

    enum CreationSource {
        case commandLine, form, interactiveForm
    }

    func createMachine(_ parameters: ControlRequest.CreateParameters, source: CreationSource) async -> ControlResponse {
        var parameters = parameters
        if source != .commandLine {
            parameters.name = parameters.name?.trimmingCharacters(in: .whitespacesAndNewlines)
            parameters.user = parameters.user?.trimmingCharacters(in: .whitespaces)
            guard parameters.name?.isEmpty == false else {
                return .failure("Enter a name for the virtual machine.")
            }
            for path in [parameters.installerPath, parameters.restoreImagePath].compactMap({ $0 }) {
                guard path.hasPrefix("/"), !path.contains("\0") else {
                    return .failure("Choose an installer by its absolute path.")
                }
            }
            if let count = parameters.cpuCount, !(1...HostResources.cpuCount).contains(count), parameters.template == nil {
                return .failure("Choose between 1 and \(HostResources.cpuCount) processors.")
            }
            if parameters.logsInAutomatically != nil, parameters.distribution != ControlRequest.CreateParameters.macOS {
                return .failure("Automatic login is a macOS setting.")
            }
        } else if parameters.installerURL != nil || parameters.scriptSources != nil || parameters.windowsDisplay != nil
                    || parameters.fullName != nil || parameters.logsInAutomatically != nil {
            return .failure("These settings need create-from-form.")
        }
        if let template = parameters.template {
            return await createMachine(fromTemplate: template, parameters, source: source)
        }
        if parameters.distribution == ControlRequest.CreateParameters.windows {
            return await createWindowsMachine(parameters, source: source)
        }
        let isMac = parameters.distribution == ControlRequest.CreateParameters.macOS
        let installer: LinuxInstallerRequest.Media?
        if source != .commandLine, !isMac, parameters.installerPath != nil || parameters.installerURL != nil {
            do {
                installer = try parameters.linuxInstaller()
            } catch {
                return .failure(error.localizedDescription)
            }
        } else {
            installer = nil
        }
        let distribution = DistributionCatalog.quickCreate.first { $0.id == parameters.distribution }
        guard isMac || distribution != nil || installer != nil else {
            let systems = [ControlRequest.CreateParameters.macOS, ControlRequest.CreateParameters.windows] + DistributionCatalog.quickCreate.map(\.id)
            return .failure("Unknown system “\(parameters.distribution)”. Available: \(systems.joined(separator: ", ")).")
        }
        if installer == nil, parameters.installerPath != nil || parameters.installerURL != nil {
            return .failure("--iso is for Windows. Linux installs from its image, and macOS from a restore image (--ipsw).")
        }
        let family: GuestFamily = isMac ? .macOS : .linux
        var setupScripts: [SetupScript] = []
        if parameters.scripts?.isEmpty == false {
            guard let distribution else { return .failure("A setup script is for a Linux image, not for macOS.") }
            do {
                setupScripts = try await parameters.selectedScripts(for: distribution, in: scriptsDirectory)
            } catch SetupScript.ScriptError.unknown(let name, let system, let available) {
                return .failure(SetupScript.ScriptError.unknown(name: name, system: system, available: available).localizedDescription)
            } catch {
                return .failure("Couldn't read the setup script: \(error.localizedDescription)")
            }
            if let desktop = setupScripts.first(where: \.requiresPassword), (parameters.password ?? "").isEmpty {
                return .failure("\(desktop.name) is a desktop, which needs a password to sign in with at its login screen. Add --password <password>.")
            }
        }
        var name = parameters.name ?? distribution?.name.replacingOccurrences(of: " LTS", with: "") ?? "macOS"
        if parameters.name == nil {
            let base = name
            var counter = 2
            while isNameTaken(name) {
                name = "\(base) \(counter)"
                counter += 1
            }
        } else if isNameTaken(name) {
            return .failure(nameTakenProblem(name))
        }
        // Sizes are in GB. One typed in bytes would overflow further down.
        if let memory = parameters.memoryGigabytes, !(1...Int(HostResources.memorySize / HostResources.gibibyte)).contains(memory) {
            return .failure("\(memory) GB of memory is more than this Mac has. The size is in GB.")
        }
        if let disk = parameters.diskGigabytes, !(1...HostResources.maximumDiskGigabytes).contains(disk) {
            return .failure("\(disk) GB is more than a disk can have (\(HostResources.maximumDiskGigabytes) GB). The size is in GB.")
        }
        let cpuCount = parameters.cpuCount ?? HostResources.recommendedCPUCount(for: family)
        // What nobody asked for by number is at least what the setup scripts need.
        let memorySize = parameters.memoryGigabytes.map { UInt64($0) * HostResources.gibibyte }
            ?? max(HostResources.recommendedMemorySize(for: family), UInt64(setupScripts.minimumMemoryGigabytes ?? 0) * HostResources.gibibyte)
        let diskCapacity = parameters.diskGigabytes.map { UInt64($0) * HostResources.gibibyte }
            ?? max(HostResources.recommendedDiskCapacity(for: family), UInt64(setupScripts.minimumDiskGigabytes ?? 0) * HostResources.gibibyte)
        if let distribution, let problem = setupScripts.problem(for: distribution, memorySize: memorySize, diskCapacity: diskCapacity) {
            return .failure(problem)
        }
        let location: URL?
        do {
            location = try creationFolder(at: parameters.location)
        } catch {
            return .failure(error.localizedDescription)
        }
        let installsSSHKey = parameters.installsSSHKey ?? true
        let usesRosetta = parameters.rosetta ?? false
        if usesRosetta {
            guard !isMac else { return .failure("Rosetta is for Linux guests. A macOS guest runs x86-64 programs by itself.") }
            guard VZLinuxRosettaDirectoryShare.availability == .installed else {
                return .failure("Rosetta isn't installed on this Mac. Install it with: softwareupdate --install-rosetta")
            }
        }

        let usesNestedVirtualization = parameters.nestedVirtualization ?? false
        if usesNestedVirtualization {
            guard !isMac else { return .failure("--nested-virt is for Linux guests.") }
            guard VZGenericPlatformConfiguration.isNestedVirtualizationSupported else {
                return .failure("This Mac can't run virtual machines inside a virtual machine: that takes an M3 or later. Leave out --nested-virt.")
            }
        }

        if isMac, parameters.acceleratesGraphics != nil {
            return .failure("--gpu and --no-gpu are for Linux guests. A macOS guest draws with this Mac's GPU by itself.")
        }
        let acceleratesGraphics = parameters.acceleratesGraphics ?? false
        if acceleratesGraphics {
            guard !usesRosetta else { return .failure("A machine with --gpu runs on QEMU, which has no Rosetta. Use --no-gpu to use Rosetta, or leave out --rosetta to use the GPU.") }
            guard !usesNestedVirtualization else { return .failure("A machine with --gpu runs on QEMU, which can't run virtual machines inside it. Use --no-gpu with --nested-virt, or leave out --nested-virt to use the GPU.") }
            guard qemuProvider?.canAccelerateGraphics == true else {
                return .failure("Graphics acceleration needs QEMU with OpenGL, which this copy of SwiftVM was built without.")
            }
        }

        let compressesDisk = parameters.compressed ?? false
        if compressesDisk, isMac {
            return .failure("The disk of a macOS machine can't be kept compressed: its files are compressed already.")
        }

        let start: () -> MachineCreation
        if let installer {
            let request = LinuxInstallerRequest(
                name: name, media: installer, cpuCount: cpuCount, memorySize: memorySize, diskCapacity: diskCapacity,
                nestedVirtualization: usesNestedVirtualization, compressesDisk: compressesDisk,
                acceleratesGraphics: acceleratesGraphics, location: location
            )
            start = { self.create(request) }
        } else if let distribution {
            // A name that was asked for has to be one Linux takes. Without one, the Mac user's is made to fit.
            let userName = parameters.user ?? CloudInitSeed.userName(from: NSUserName())
            if let problem = CloudInitSeed.problem(withUserName: userName) {
                return .failure("“\(userName)” can't be the user name. \(problem)")
            }
            if !installsSSHKey, (parameters.password ?? "").isEmpty {
                return .failure("Without your SSH key the account needs a password, otherwise nobody can sign in. Add --password <password>.")
            }
            let selectedKey: SSHKeyManager.KeyPair?
            do { selectedKey = try await selectedSSHKey(for: parameters) }
            catch { return .failure(error.localizedDescription) }
            let request = LinuxQuickCreateRequest(
                name: name,
                distribution: distribution,
                cpuCount: cpuCount,
                memorySize: memorySize,
                diskCapacity: diskCapacity,
                userName: userName,
                fullName: NSFullUserName(),
                password: parameters.password ?? "",
                installsSSHKey: installsSSHKey,
                selectedSSHKey: selectedKey,
                rosetta: usesRosetta,
                nestedVirtualization: usesNestedVirtualization,
                compressesDisk: compressesDisk,
                acceleratesGraphics: acceleratesGraphics,
                setupScripts: setupScripts,
                location: location
            )
            start = { self.create(request) }
        } else {
            var image: MacRestoreImage?
            if let path = parameters.restoreImagePath {
                do {
                    image = try await MacRestoreImage.load(from: URL(fileURLWithPath: path))
                } catch {
                    return .failure("Couldn't read the restore image: \(error.localizedDescription)")
                }
            }
            // Without an image the latest macOS is installed, which sets up the account by itself.
            var account: GuestProvisioning?
            if image?.supportsProvisioning ?? true {
                let userName = parameters.user ?? NSUserName()
                if let problem = GuestProvisioning.problem(withUserName: userName) {
                    return .failure("“\(userName)” can't be the account name. \(problem)")
                }
                guard let password = parameters.password, !password.isEmpty else {
                    return .failure("macOS needs a password for the account. Add --password <password>.")
                }
                // Without the key nothing signs in over SSH by itself, so Remote Login stays off, as it
                // does when the form is told the same.
                let provisioning = parameters.macAccount(user: userName, password: password)
                do {
                    try provisioning.validateForMacOS()
                } catch {
                    return .failure("macOS can't create that account: \(error.localizedDescription)")
                }
                account = provisioning
            }
            guard !parameters.hasExplicitSSHIdentity || account?.enablesRemoteLogin == true else {
                return .failure("An explicit SSH identity needs a macOS image that provisions an account with Remote Login.")
            }
            let selectedKey: SSHKeyManager.KeyPair?
            do { selectedKey = try await selectedSSHKey(for: parameters) }
            catch { return .failure(error.localizedDescription) }
            let request = MacInstallRequest(
                name: name,
                image: image,
                cpuCount: cpuCount,
                memorySize: memorySize,
                diskCapacity: diskCapacity,
                account: account,
                installsSSHKey: installsSSHKey,
                selectedSSHKey: selectedKey,
                location: location
            )
            start = { self.create(request) }
        }
        return await finishCreating(named: name, starting: parameters.start, source: source, start)
    }

    /// Installs Windows into a new machine, from Microsoft's download or the disc that `--iso` names.
    private func createWindowsMachine(_ parameters: ControlRequest.CreateParameters, source: CreationSource) async -> ControlResponse {
        guard parameters.installerURL == nil else { return .failure("Choose a local Windows installer or download Windows.") }
        guard parameters.scripts == nil else { return .failure("Setup scripts are for Linux machines.") }
        guard parameters.rosetta == nil else { return .failure("Rosetta is for Linux guests. Windows on Arm runs x86-64 programs by itself.") }
        guard parameters.nestedVirtualization == nil else { return .failure("--nested-virt is for Linux guests.") }
        guard parameters.restoreImagePath == nil else { return .failure("--ipsw is for macOS. Windows installs from an ISO, with --iso.") }
        guard qemuProvider?.isAvailable == true else { return .failure(QEMUError.notInstalled.localizedDescription) }
        let canAccelerateGraphics = qemuProvider?.canAccelerateWindowsGraphics == true
        if parameters.acceleratesGraphics == true, !canAccelerateGraphics {
            return .failure("This copy of SwiftVM can't give Windows the Mac's GPU: its QEMU was built without Direct3D. Leave out --gpu.")
        }
        var name = parameters.name ?? "Windows 11"
        if parameters.name == nil {
            let base = name
            var counter = 2
            while isNameTaken(name) {
                name = "\(base) \(counter)"
                counter += 1
            }
        } else if isNameTaken(name) {
            return .failure(nameTakenProblem(name))
        }
        if let memory = parameters.memoryGigabytes, !(4...Int(HostResources.memorySize / HostResources.gibibyte)).contains(memory) {
            return .failure("Windows needs 4 GB of memory or more, and no more than this Mac has. The size is in GB.")
        }
        if let disk = parameters.diskGigabytes, !(64...HostResources.maximumDiskGigabytes).contains(disk) {
            return .failure("A Windows disk can be from 64 GB to \(HostResources.maximumDiskGigabytes) GB. The size is in GB.")
        }
        let userName = parameters.user ?? (WindowsSetup.problem(withUserName: NSUserName()) == nil ? NSUserName() : "user")
        if let problem = WindowsSetup.problem(withUserName: userName) {
            return .failure("“\(userName)” can't be the account name. \(problem)")
        }
        guard let password = parameters.password, WindowsSetup.problem(withPassword: password) == nil else {
            return .failure("Windows needs a password for the account. Add --password <password>.")
        }
        var media = WindowsInstallRequest.Media.download
        if let path = parameters.installerPath {
            let url = URL(fileURLWithPath: path)
            do {
                _ = try await Task.detached(priority: .userInitiated) { try WindowsInstaller.inspect(url) }.value
            } catch {
                return .failure(error.localizedDescription)
            }
            media = .localFile(url)
        }
        let location: URL?
        do {
            location = try creationFolder(at: parameters.location)
        } catch {
            return .failure(error.localizedDescription)
        }
        let selectedKey: SSHKeyManager.KeyPair?
        do { selectedKey = try await selectedSSHKey(for: parameters) }
        catch { return .failure(error.localizedDescription) }
        let display: DisplayConfiguration
        if let size = parameters.windowsDisplay {
            guard (1...8192).contains(size.width), (1...8192).contains(size.height), (1...4).contains(size.scale) else {
                return .failure("Choose a valid Windows display size and scale.")
            }
            display = DisplayConfiguration(widthInPixels: size.width, heightInPixels: size.height,
                                           pixelsPerInch: Int((size.scale * 72).rounded()), adapter: .framebuffer)
        } else {
            display = initialWindowsDisplay?() ?? DisplayConfiguration(widthInPixels: 2560, heightInPixels: 1600, adapter: .framebuffer)
        }
        let request = WindowsInstallRequest(
            name: name,
            media: media,
            cpuCount: parameters.cpuCount ?? HostResources.recommendedCPUCount(for: .windows),
            memorySize: parameters.memoryGigabytes.map { UInt64($0) * HostResources.gibibyte } ?? HostResources.recommendedMemorySize(for: .windows),
            diskCapacity: parameters.diskGigabytes.map { UInt64($0) * HostResources.gibibyte } ?? HostResources.recommendedDiskCapacity(for: .windows),
            display: display,
            userName: userName,
            fullName: parameters.fullName ?? NSFullUserName(),
            password: password,
            installsSSHKey: parameters.installsSSHKey ?? true,
            selectedSSHKey: selectedKey,
            compressesDisk: parameters.compressed ?? false,
            acceleratesGraphics: parameters.acceleratesGraphics ?? false,
            location: location
        )
        return await finishCreating(named: name, starting: parameters.start, source: source) { self.create(request) }
    }

    /// Makes a machine from a template, which brings its system, its account and whatever was set up
    /// in it. Its name, its hardware and where it is kept are the new machine's own.
    private func createMachine(fromTemplate identifier: String, _ parameters: ControlRequest.CreateParameters, source: CreationSource) async -> ControlResponse {
        guard parameters.user == nil, parameters.password == nil, parameters.restoreImagePath == nil,
              parameters.installerPath == nil, parameters.installerURL == nil, parameters.scripts == nil, parameters.rosetta == nil,
              parameters.fullName == nil, parameters.logsInAutomatically == nil, parameters.windowsDisplay == nil,
              parameters.nestedVirtualization == nil,
              parameters.installsSSHKey == nil, parameters.compressed == nil, parameters.acceleratesGraphics == nil
        else {
            return .failure("A machine made from a template keeps the template's system and account. Only its name, processors, memory, disk size and folder can be set.")
        }
        let template: VMTemplate
        do {
            template = try templateForEdit(identifier, interactive: source == .interactiveForm)
        } catch {
            return .failure(error.localizedDescription)
        }
        let name = parameters.name ?? nameForMachine(from: template)
        if parameters.name != nil, isNameTaken(name) {
            return .failure(nameTakenProblem(name))
        }
        // Sizes are in GB. One typed in bytes would overflow further down.
        if let memory = parameters.memoryGigabytes, !(1...Int(HostResources.memorySize / HostResources.gibibyte)).contains(memory) {
            return .failure("\(memory) GB of memory is more than this Mac has. The size is in GB.")
        }
        var diskCapacity: UInt64?
        if let disk = parameters.diskGigabytes {
            guard (1...HostResources.maximumDiskGigabytes).contains(disk) else {
                return .failure("\(disk) GB is more than a disk can have (\(HostResources.maximumDiskGigabytes) GB). The size is in GB.")
            }
            let capacity = UInt64(disk) * HostResources.gibibyte
            let current = template.configuration.systemDisk?.capacity ?? 0
            guard capacity >= current else {
                let size = ByteCountFormatter.string(fromByteCount: Int64(clamping: current), countStyle: .binary)
                return .failure("The template's disk is \(size). A disk can grow, but it can't shrink.")
            }
            diskCapacity = capacity > current ? capacity : nil
        }
        let location: URL?
        do {
            location = try creationFolder(at: parameters.location)
        } catch {
            return .failure(error.localizedDescription)
        }
        let request = TemplateCreateRequest(
            name: name, template: template, cpuCount: parameters.cpuCount,
            memorySize: parameters.memoryGigabytes.map { UInt64($0) * HostResources.gibibyte },
            diskCapacity: diskCapacity, location: location
        )
        return await finishCreating(named: name, starting: parameters.start, source: source) { self.create(request) }
    }

    /// The folder a machine is to be created in, made sure that it can be kept there. `nil` is the folder
    /// for new machines.
    private func creationFolder(at path: String?) throws -> URL? {
        guard let path else { return nil }
        guard path.hasPrefix("/") else {
            throw VMError.invalidConfiguration("The folder to keep the machine in has to be given from the root.")
        }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try library.prepareFolder(folder)
        return folder
    }

    /// Has `start` create the machine called `name`, waits until it is in the library, starts it if
    /// that was asked for, and answers for all of it.
    private func finishCreating(named name: String, starting startsMachine: Bool, source: CreationSource, _ start: () -> MachineCreation) async -> ControlResponse {
        // The app could quit or another request could claim the name while checking an image or key.
        guard !isQuittingUnattended, !isClosingDown else { return .failure("\(AppIdentity.current.name) is quitting.") }
        guard !isNameTaken(name) else { return .failure(nameTakenProblem(name)) }
        let result: Result<VirtualMachine, any Error> = await withCheckedContinuation { continuation in
            let creation = start()
            creation.onFinish = { continuation.resume(returning: $0) }
        }
        switch result {
        case .success(let machine):
            // Machines made from the command line are often worked by scripts and AI agents, which
            // shouldn't be handed whatever was copied on this Mac. `swiftvm share-clipboard` turns it on.
            var note: String?
            if source == .commandLine, machine.configuration.clipboard.isShared {
                do {
                    try machine.updateConfiguration { $0.clipboard.isShared = false }
                } catch {
                    note = "“\(machine.name)” shares this Mac's clipboard, because turning that off failed: \(error.localizedDescription) `swiftvm share-clipboard \(machine.configuration.ssh.alias) off` tries again."
                }
            }
            if startsMachine {
                guard !isQuittingUnattended else {
                    return .failure("“\(machine.name)” was created but not started, because \(AppIdentity.current.name) is quitting.")
                }
                await machine.start()
                if let error = machine.lastError, source == .commandLine {
                    machine.lastError = nil
                    return .failure("\(error.title): \(error.message)" + (note.map { " " + $0 } ?? ""))
                }
            }
            var response = success(machine)
            response.note = note
            return response
        case .failure(let error):
            // An interactive client follows the failed row or its removal on cancellation.
            if source == .interactiveForm { return ControlResponse(ok: true) }
            // The caller reports the failure; don't leave a failed row behind in the menu bar panel.
            if source == .commandLine { dismissFailedCreations(named: name) }
            // Called off from the menu bar panel, or by `swiftvm delete` in another terminal.
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                return .failure("Creating “\(name)” was cancelled.")
            }
            return .failure(error.localizedDescription)
        }
    }
}
