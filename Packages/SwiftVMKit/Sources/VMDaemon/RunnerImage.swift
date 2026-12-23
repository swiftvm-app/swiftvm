import Foundation
import Installers
import Observation
import QEMUEngine
import SSHIntegration
import SwiftVMProtocol
import VMCore

/// Builds the templates that GitHub jobs run in copies of: `runner-linux` and so on.
///
/// Each is a new machine that a script sets up. It is saved as a template once everything has worked, and
/// then deleted. When something doesn't work the machine stays, for whoever wants to look into it.
@MainActor @Observable
final class RunnerImages {
    /// Makes the machine for an image, sets it up and shuts it down. Says what it is doing through `step`.
    typealias Prepare = @MainActor (_ request: RunnerImageRequest, _ family: GuestFamily, _ name: String, _ step: (String) -> Void) async throws -> VirtualMachine

    @ObservationIgnored private unowned let host: MachineHost
    @ObservationIgnored private let prepare: Prepare
    private var images: [GuestFamily: RunnerSnapshot.Image] = [:]
    /// Those whose machine was kept when they couldn't be built.
    private var kept: Set<GuestFamily> = []

    init(host: MachineHost, prepare: Prepare? = nil) {
        self.host = host
        self.prepare = prepare ?? { [unowned host] in try await host.prepareRunnerImage($0, of: $1, named: $2, step: $3) }
    }

    /// Those that are being built, and those that couldn't be. Once the machine that was kept is deleted,
    /// the person has seen to it, or called the build off.
    var shown: [RunnerSnapshot.Image] {
        GuestFamily.allCases.compactMap { family in
            images[family].flatMap { !kept.contains(family) || host.isNameTaken($0.machine) ? $0 : nil }
        }
    }

    /// Starts building an image. ``shown`` has it until its template is there.
    func build(_ request: RunnerImageRequest) throws {
        guard let family = GuestFamily(rawValue: request.system) else {
            throw RunnerProblem("SwiftVM has no image for GitHub jobs of “\(request.system)”")
        }
        guard request.xcodePath == nil || family == .macOS else { throw RunnerProblem("Xcode is for the image of macOS") }
        guard request.includesBuildTools != true || family == .windows else { throw RunnerProblem("Visual Studio Build Tools are for the image of Windows") }
        try host.checkRunnerImage(request, of: family)
        guard !host.isQuittingUnattended, !host.isClosingDown else { throw RunnerProblem("SwiftVM is quitting") }
        let name = "runner-\(RunnerSource.word(for: family))"
        if let image = images[family], image.problem == nil { throw RunnerProblem("“\(name)” is being built already") }
        host.templates.load()
        guard request.replaces == true || !host.templates.isNameTaken(name) else {
            throw RunnerProblem("There is a template named “\(name)” already. Build a new one with --replace")
        }
        let machine = "\(name)-image"
        guard !host.isNameTaken(machine) else {
            throw RunnerProblem("A virtual machine named “\(machine)” is there, perhaps from an earlier build. Delete it first: `swiftvm delete \(machine)`")
        }
        kept.remove(family)
        images[family] = .init(system: family.rawValue, machine: machine, step: "Creating the machine")
        Task {
            do {
                try await build(request, of: family, named: name, in: machine)
                images[family] = nil
            } catch {
                if host.isNameTaken(machine) { kept.insert(family) }
                images[family]?.problem = problem(error, in: machine)
            }
        }
    }

    private func build(_ request: RunnerImageRequest, of family: GuestFamily, named name: String, in machineName: String) async throws {
        let machine = try await prepare(request, family, machineName) { images[family]?.step = $0 }
        images[family]?.step = "Saving the template"
        let old = request.replaces == true ? host.templates.templates.first { $0.name.lowercased() == name } : nil
        // Until the new one is whole, jobs go on in copies of the old one.
        let new = try await host.saveTemplate(of: machine, named: old == nil ? name : host.templates.availableName(from: name))
        // Whoever gave the old one another name meanwhile wants to keep it.
        let replaced = host.templates.templates.first { $0.id == old?.id && $0.name.lowercased() == name }
        let oldName = host.templates.availableName(from: name)
        do {
            if let replaced { try host.templates.rename(replaced, to: oldName) }
            try host.templates.rename(new, to: name)
        } catch {
            if let replaced { try host.templates.rename(replaced, to: name) }
            try host.templates.remove(new, movingToTrash: false)
            throw error
        }
        var problems: [String] = []
        do {
            try host.library.remove(machine, movingToTrash: false)
            host.sshWriter.forgetHostKey(for: machine.configuration.ssh.alias)
        } catch {
            problems.append("“\(machine.name)” couldn't be deleted: \(MachineHost.sentence(error.localizedDescription))")
        }
        if let replaced {
            do {
                try await remove(replaced, named: oldName)
            } catch {
                problems.append("The old one is still there as “\(oldName)”: \(MachineHost.sentence(error.localizedDescription))")
            }
        }
        guard problems.isEmpty else { throw RunnerProblem("The template “\(name)” is ready, but not everything could be deleted. \(problems.joined(separator: " "))") }
    }

    /// Deletes the template that was replaced, once no machine is being made from it, unless it gets another
    /// name until then. Nothing says when that is, so this looks every 100 ms, for a minute at most. It goes
    /// where deleted machines go, as someone may have made it by hand.
    private func remove(_ template: VMTemplate, named name: String) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while host.templates.templates.contains(where: { $0.id == template.id && $0.name == name }) {
            do {
                return try host.templates.remove(template, movingToTrash: !host.settings.deletesMachinesPermanently)
            } catch where ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    private func problem(_ error: any Error, in machine: String) -> String {
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return "The build was called off." }
        let reason = MachineHost.sentence(error.localizedDescription)
        guard host.isNameTaken(machine) else { return reason }
        return "\(reason) “\(machine)” is kept for you to look into. Delete it before you build again."
    }
}

extension MachineHost {
    /// The account that jobs run as in SwiftVM's images.
    private static let runnerAccount = "runner"
    /// Two hours, most of which is for downloads in the guest.
    private static let runnerImagePatience: TimeInterval = 7200

    /// Finds out now what would otherwise come up after an hour.
    func checkRunnerImage(_ request: RunnerImageRequest, of family: GuestFamily) throws {
        guard family != .windows || qemuProvider?.isAvailable == true else { throw QEMUError.notInstalled }
        guard family == .macOS else { return }
        guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= GuestProvisioning.minimumMacOSMajorVersion else {
            throw RunnerProblem("An image of macOS can be built on macOS 27 and later. To make the template by hand: https://swiftvm.app/docs/features/github-runners/#getting-ready")
        }
        guard let path = request.xcodePath else { return }
        guard path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path + "/Contents/Developer/usr/bin/xcodebuild") else {
            throw RunnerProblem("“\(path)” isn't an Xcode app")
        }
    }

    func prepareRunnerImage(
        _ request: RunnerImageRequest, of family: GuestFamily, named name: String, step: (String) -> Void
    ) async throws -> VirtualMachine {
        // For what is only needed while the image is built. A build that is cut off leaves it to macOS to clear.
        let folder = FileManager.default.temporaryDirectory.appending(path: "swiftvm-\(name)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }

        // Nobody needs to know it. Copies share a network, where one job could sign in to another one's copy
        // with it, so the image's script closes every way in that takes it.
        let password = UUID().uuidString.lowercased()
        let machine = try await createRunnerMachine(of: family, named: name, password: password, folder: folder)
        step("Starting \(family.displayName) for the first time")
        await machine.start()
        if let error = machine.lastError, !machine.state.isActive { throw RunnerProblem(error.message) }
        if let problem = await waitUntilReady(machine, timeout: .seconds(3600)) { throw try whyItEnded(machine, or: problem) }
        do {
            if let xcode = request.xcodePath {
                step("Copying Xcode")
                try await copyXcode(at: URL(fileURLWithPath: xcode), into: machine)
            }
            step("Installing what jobs need")
            try await setUpRunnerImage(request, in: machine, folder: folder)
        } catch {
            throw try whyItEnded(machine, or: error.localizedDescription)
        }
        step("Shutting down")
        await shutDown(machine)
        // Windows may have something left to install then.
        guard await waitForState(of: machine, timeout: .seconds(600), where: { $0 == .stopped }) else {
            throw RunnerProblem("the machine didn't shut down")
        }
        try await forgetRunnerAccount(of: machine)
        return machine
    }

    /// A machine that was deleted while it was being set up calls the build off.
    private func whyItEnded(_ machine: VirtualMachine, or problem: String) throws -> RunnerProblem {
        guard library.machine(id: machine.id) != nil else { throw CancellationError() }
        return RunnerProblem(problem)
    }

    private func createRunnerMachine(of family: GuestFamily, named name: String, password: String, folder: URL) async throws -> VirtualMachine {
        let cpuCount = HostResources.recommendedCPUCount(for: family)
        let memorySize = HostResources.recommendedMemorySize(for: family)
        let diskCapacity = HostResources.recommendedDiskCapacity(for: family)
        // Jobs can read who the account belongs to, so it doesn't say.
        let account = Self.runnerAccount
        let creation: MachineCreation
        switch family {
        case .linux:
            guard let distribution = DistributionCatalog.quickCreate.first(where: { $0.id == "ubuntu-24.04" }),
                  let docker = SetupScriptCatalog.builtIn.first(where: { $0.id == "docker" })
            else { throw RunnerProblem("the image's system is missing from this copy of SwiftVM") }
            creation = create(LinuxQuickCreateRequest(
                name: name, distribution: distribution, cpuCount: cpuCount, memorySize: memorySize, diskCapacity: diskCapacity,
                userName: account, fullName: "", password: password, installsSSHKey: false, rosetta: false, setupScripts: [docker]
            ))
        case .macOS:
            // The guest tools get into macOS over SSH. This key does that and nothing else.
            let key = try await Task.detached { try SSHKeyManager.managedKeyPair(in: folder.appending(path: "ssh", directoryHint: .isDirectory)) }.value
            creation = create(MacInstallRequest(
                name: name, image: nil, cpuCount: cpuCount, memorySize: memorySize, diskCapacity: diskCapacity,
                account: GuestProvisioning(fullName: account, userName: account, password: password),
                // Jobs don't need the guest tools to see the desktop.
                installsSSHKey: true, selectedSSHKey: key, allowsReadingDesktop: false
            ))
        case .windows:
            creation = create(WindowsInstallRequest(
                name: name, media: .download, cpuCount: cpuCount, memorySize: memorySize, diskCapacity: diskCapacity,
                display: DisplayConfiguration(widthInPixels: 2560, heightInPixels: 1600, adapter: .framebuffer),
                userName: account, fullName: "", password: password, installsSSHKey: false
            ))
        }
        let result: Result<VirtualMachine, any Error> = await withCheckedContinuation { continuation in
            creation.onFinish = { continuation.resume(returning: $0) }
        }
        // The build tells why, and a row that stays would keep the name from the next one.
        dismissFailedCreations(named: name)
        return try result.get()
    }

    /// Copies the app as an archive, which keeps the links in it. A shared folder doesn't.
    private func copyXcode(at xcode: URL, into machine: VirtualMachine) async throws {
        // It is called Xcode.app in the image, whatever it is called here.
        let unpack = #"cd /Applications && mkdir .xcode && tar --no-same-owner -xf - -C .xcode && mv .xcode/*.app Xcode.app && rmdir .xcode"#
        try await machine.send([xcode.resolvingSymlinksInPath()], to: .init(arguments: ["/bin/sh", "-c", unpack], user: "root"))
    }

    /// Runs the image's script in the guest, as root, with what it installs next to it.
    private func setUpRunnerImage(_ request: RunnerImageRequest, in machine: VirtualMachine, folder: URL) async throws {
        let family = machine.configuration.os.family
        let script = try RunnerScripts.image(for: family)
        // Downloads aren't kept: the next version may have the same name, and an image is rarely built again.
        let downloader = ImageDownloader(cacheDirectory: folder)
        func fetch(_ image: RemoteImage) async throws -> URL { try await downloader.fetch(image) { _ in } }
        if family == .windows {
            let place = #"C:\ProgramData\SwiftVM\runner-image"#
            let git = try await fetch(RunnerImageDownloads.git)
            let powerShell = try await fetch(RunnerImageDownloads.powerShell)
            let buildTools = request.includesBuildTools == true ? try await fetch(RunnerImageDownloads.buildTools) : nil
            _ = try await machine.collect(.exec(.init(arguments: ["cmd.exe", "/c", "mkdir", place], user: "root")))
            try await machine.send([script, git, powerShell] + (buildTools.map { [$0] } ?? []), to: .init(
                arguments: ["tar.exe", "-xf", "-", "-C", place], user: "root"
            ))
            var arguments = Self.powerShell + ["-File", "\(place)\\\(script.lastPathComponent)", "-Account", Self.runnerAccount]
            arguments += ["-Git", git.lastPathComponent, "-PowerShell", powerShell.lastPathComponent]
            if let buildTools { arguments += ["-BuildTools", buildTools.lastPathComponent] }
            _ = try await machine.collect(.exec(.init(arguments: arguments, user: "root")), patience: Self.runnerImagePatience)
            _ = try await machine.collect(.exec(.init(arguments: ["cmd.exe", "/c", "rmdir", "/s", "/q", place], user: "root")))
        } else {
            let place = "/var/tmp/swiftvm-runner-image"
            let files = family == .macOS ? [script, try await fetch(RunnerImageDownloads.homebrew)] : [script]
            try await machine.send(files, to: .init(
                arguments: ["/bin/sh", "-c", #"mkdir "$1" && tar --no-same-owner -xf - -C "$1""#, "swiftvm-runner", place], user: "root"
            ))
            let run = #"/bin/bash "$1/$2" "$3" && rm -r "$1""#
            _ = try await machine.collect(.exec(.init(
                arguments: ["/bin/sh", "-c", run, "swiftvm-runner", place, script.lastPathComponent, Self.runnerAccount], user: "root"
            )), patience: Self.runnerImagePatience)
        }
    }

    /// Takes out of the machine what only making it took, before copies carry it.
    private func forgetRunnerAccount(of machine: VirtualMachine) async throws {
        // The claim also makes sure that the template can be saved next, when there is nothing to change.
        try await onceReleased {
            try machine.withPackageOwnership { try machine.updateConfiguration { $0.ssh.identityFile = nil } }
        }
        guard machine.configuration.os.family == .linux else { return }
        let (seed, name) = (machine.bundle.seedImageURL, machine.configuration.ssh.alias)
        let macAddress = machine.configuration.networkInterfaces.first?.macAddress
        try await Task.detached { try CloudInitSeed.reissue(at: seed, hostName: name, macAddress: macAddress) }.value
    }
}
