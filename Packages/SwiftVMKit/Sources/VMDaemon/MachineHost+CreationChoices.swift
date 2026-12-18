import Foundation
import Installers
import SwiftVMProtocol
import VMCore
import VZEngine

extension MachineHost {
    static func suggestedUserName(for family: GuestFamily, from name: String) -> String {
        switch family {
        case .linux:
            return CloudInitSeed.userName(from: name)
        case .macOS:
            let candidate = GuestProvisioning.problem(withUserName: name) == nil ? name : CloudInitSeed.userName(from: name)
            return GuestProvisioning.problem(withUserName: candidate) == nil ? candidate : "user"
        case .windows:
            return WindowsSetup.problem(withUserName: name) == nil ? name : "user"
        }
    }

    func creationChoice(_ request: ControlRequest) async throws -> ControlResponse {
        var reply = ControlResponse(ok: true)
        switch request.command {
        case .nameAvailable:
            guard let name = request.name?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                return .failure("Missing machine name.")
            }
            reply.nameAvailable = !name.isEmpty && !isNameTaken(name)
        case .validateAccount:
            guard let form = request.create else { return .failure("Missing account.") }
            if let problem = try form.accountProblem(interactive: request.interactive == true) { return .failure(problem) }
        case .restoreImage:
            let image: MacRestoreImage
            if request.location != nil {
                image = try await MacRestoreImage.load(from: request.localURL())
            } else {
                image = try await MacRestoreImage.latestSupported()
            }
            let remote = RemoteImage(url: image.url)
            let cached = image.isRemote && downloader.isCached(remote)
            let size = image.isRemote && !cached ? await downloader.remoteSize(of: remote) : nil
            reply.restoreImage = .init(
                os: image.guestOS, majorVersion: image.majorVersion, supportsProvisioning: image.supportsProvisioning,
                minimumCPUCount: image.requirements?.minimumCPUCount, minimumMemorySize: image.requirements?.minimumMemorySize,
                isCached: cached, downloadSize: size, minimumProvisioningVersion: GuestProvisioning.minimumMacOSMajorVersion
            )
        case .detectWindowsISO, .inspectWindowsISO:
            let url = try request.localURL()
            if request.command == .detectWindowsISO {
                reply.looksLikeWindows = await Task.detached { WindowsInstaller.looksLikeWindows(url) }.value
            } else {
                reply.windowsLanguage = try await Task.detached { try WindowsInstaller.inspect(url) }.value
            }
        case .distributions:
            reply.distributions = DistributionCatalog.builtIn.map { system in
                .init(id: system.id, distribution: system.distribution, name: system.name, summary: system.summary,
                      hasCloudImage: system.cloudImage != nil,
                      installers: system.installers.map { .init(name: $0.name, url: $0.url.absoluteString) })
            }
        case .validateSetup:
            guard let form = request.create,
                  let system = DistributionCatalog.quickCreate.first(where: { $0.id == form.distribution }),
                  let memory = form.memoryGigabytes, (1...Int(HostResources.memorySize / HostResources.gibibyte)).contains(memory),
                  let disk = form.diskGigabytes, (1...HostResources.maximumDiskGigabytes).contains(disk) else {
                return .failure("Choose a Linux image, memory and disk size.")
            }
            let scripts = try await form.selectedScripts(for: system, in: scriptsDirectory)
            if let problem = scripts.problem(for: system, memorySize: UInt64(memory) * HostResources.gibibyte,
                                              diskCapacity: UInt64(disk) * HostResources.gibibyte) {
                return .failure(problem)
            }
            reply.usesPreparedImage = system.preparedImage(for: scripts) != nil
        case .scriptCatalog, .readSetupScript, .saveSetupScript, .makeScriptsDirectory:
            return try await Self.scriptChoice(request, in: scriptsDirectory)
        default:
            return .failure("Unknown creation choice.")
        }
        return reply
    }

    @concurrent private static func scriptChoice(_ request: ControlRequest, in directory: URL) async throws -> ControlResponse {
        var reply = ControlResponse(ok: true)
        switch request.command {
        case .scriptCatalog:
            let listing = SetupScriptCatalog.listing(in: directory)
            reply.setupScripts = listing.scripts.map(SetupScriptSummary.init)
            reply.scriptsDirectory = directory.path
            reply.scriptCatalog = .init(
                skipped: listing.skipped.map { .init(fileName: $0.fileName, reason: $0.reason) },
                newScriptTemplate: SetupScriptCatalog.newScriptTemplate, maximumPerMachine: SetupScript.maximumPerMachine
            )
        case .readSetupScript:
            let script = try SetupScript(contentsOf: request.localURL())
            // Only the daemon has the source of scripts picked from the catalog.
            if let selected = request.create?.scripts, !selected.isEmpty,
               SetupScriptCatalog.all(in: directory).contains(where: { selected.contains($0.id) && $0.source == script.source }) {
                return .failure("\(script.name) is added already.")
            }
            reply.setupScripts = [SetupScriptSummary(script)]
            reply.scriptSource = script.source
        case .saveSetupScript:
            guard let source = request.scriptSource, let name = request.name else { return .failure("Missing script or file name.") }
            let script = try SetupScriptCatalog.save(source: source, fileName: name, in: directory)
            reply.setupScripts = [SetupScriptSummary(script)]
        case .makeScriptsDirectory:
            reply.scriptsDirectory = try SetupScriptCatalog.makeUserDirectory(at: directory).path
        default:
            return .failure("Unknown setup script request.")
        }
        return reply
    }
}

private extension SetupScriptSummary {
    init(_ script: SetupScript) {
        self.init(
            id: script.id, name: script.name, summary: script.summary, category: script.category, systems: script.systems,
            minimumMemoryGigabytes: script.minimumMemoryGigabytes, minimumDiskGigabytes: script.minimumDiskGigabytes,
            isBuiltIn: script.origin == .builtIn
        )
        isDesktop = script.isDesktop
        requiresPassword = script.requiresPassword
        restartsWhenDone = script.restartsWhenDone
        recommendsGraphicsAcceleration = script.recommendsGraphicsAcceleration
    }
}

extension ControlRequest.CreateParameters {
    @concurrent func selectedScripts(for system: LinuxDistribution, in directory: URL) async throws -> [SetupScript] {
        try SetupScriptCatalog.scripts(for: scripts ?? [], distribution: system, in: directory, fileSources: scriptSources ?? [:])
    }

    func linuxInstaller() throws -> LinuxInstallerRequest.Media {
        guard user == nil, password == nil, fullName == nil, installsSSHKey == nil, scripts == nil,
              restoreImagePath == nil, rosetta != true else {
            throw VMError.invalidConfiguration("A Linux installer sets up its own accounts and software.")
        }
        if let path = installerPath {
            guard distribution == "linux", installerURL == nil else {
                throw VMError.invalidConfiguration("Choose either a local Linux installer or a catalog download.")
            }
            let url = URL(fileURLWithPath: path)
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw VMError.invalidConfiguration("Choose a Linux installer file.")
            }
            return .localFile(url)
        }
        // Never take a download or its checksum from a client.
        guard let system = DistributionCatalog.builtIn.first(where: { $0.id == distribution }),
              let installer = system.installers.first(where: { $0.url.absoluteString == installerURL }) else {
            throw VMError.invalidConfiguration("Choose an installer from the distribution catalog.")
        }
        return .download(system, installer)
    }

    func macAccount(user: String, password: String) -> GuestProvisioning {
        let full = fullName?.trimmingCharacters(in: .whitespaces)
        return GuestProvisioning(
            fullName: full == "" ? user : full ?? NSFullUserName(), userName: user, password: password,
            logsInAutomatically: logsInAutomatically ?? true, enablesRemoteLogin: installsSSHKey ?? true
        )
    }

    fileprivate func accountProblem(interactive: Bool) throws -> String? {
        let user = user?.trimmingCharacters(in: .whitespaces) ?? ""
        let password = password ?? ""
        switch distribution {
        case Self.macOS:
            if let problem = GuestProvisioning.problem(withUserName: user) { return problem }
            if interactive && self.password == nil { return nil }
            guard !password.isEmpty else { return "Enter a password." }
            try macAccount(user: user, password: password).validateForMacOS()
        case Self.windows:
            if let problem = WindowsSetup.problem(withUserName: user) { return problem }
            return interactive && self.password == nil ? nil : WindowsSetup.problem(withPassword: password)
        default:
            if let problem = CloudInitSeed.problem(withUserName: user) { return problem }
            if installsSSHKey == false && password.isEmpty {
                return interactive ? "Set a password or turn on SSH key sign-in, otherwise nobody can sign in."
                    : "Set a password or turn on SSH key sign-in."
            }
        }
        return nil
    }
}
