import Foundation
import GuestChannel
import Installers
import SwiftVMProtocol
import Virtualization
import VMControl
import VMCore

extension MachineHost: RunnerMachines {
    // MARK: Room on this Mac

    var runnerResources: RunnerResources {
        let up = library.machines.filter { $0.state.isActive || $0.isRestartPending }
        let taken = up.reduce(UInt64(0)) { $0 + $1.configuration.memorySize }
        let most = HostResources.maximumGuestMemorySize
        return RunnerResources(
            freeMemory: most > taken ? most - taken : 0,
            macOSGuests: up.count { $0.configuration.os.family == .macOS },
            allowsStarting: library.allowsStarting
        )
    }

    func freeRunnerDisk() async -> UInt64? {
        let path = library.machinesDirectory.path
        return await Task.detached {
            // A URL keeps the first answer it gets, and the library's lives as long as the daemon.
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
            // Disks that aren't APFS say nothing of the first, so whichever is more counts.
            let free = [values?.volumeAvailableCapacityForImportantUsage, values?.volumeAvailableCapacity.map(Int64.init)]
            return free.compactMap { $0 }.max().map { UInt64(max($0, 0)) }
        }.value
    }

    // MARK: Templates

    func checkRunnerTemplate(_ template: String, for family: GuestFamily) throws -> UInt64 {
        let template = try findTemplate(template)
        let configuration = template.configuration
        guard configuration.os.family == family else {
            throw VMError.invalidConfiguration("The template “\(template.name)” is of \(configuration.os.family.displayName), not \(family.displayName).")
        }
        guard configuration.automation.isAllowed else {
            throw VMError.invalidConfiguration("The template “\(template.name)” doesn't allow automation, which running a job in it takes. Turn it on in a machine made from it, and save that as a template.")
        }
        return configuration.memorySize
    }

    func checkRunnerDisk(of template: String) async throws {
        let template = try findTemplate(template)
        guard let source = templates.bundle(of: template)?.url else { throw Self.missingFiles(of: template) }
        let folder = library.machinesDirectory
        try library.prepareFolder(folder)
        let sharesSpace = await Task.detached {
            let keys: Set<URLResourceKey> = [.volumeIdentifierKey, .volumeSupportsFileCloningKey]
            guard let from = try? source.resourceValues(forKeys: keys), let to = try? folder.resourceValues(forKeys: keys),
                  let one = from.volumeIdentifier, let other = to.volumeIdentifier else { return false }
            return one.isEqual(other) && to.volumeSupportsFileCloning == true
        }.value
        guard sharesSpace else {
            throw VMError.invalidConfiguration("The template “\(template.name)” has to be on the same APFS disk as the folder for new machines, so that a copy of it takes no time and no space.")
        }
    }

    private static func missingFiles(of template: VMTemplate) -> VMError {
        .invalidConfiguration("The files of the template “\(template.name)” aren't there.")
    }

    // MARK: Copies

    func makeRunnerCopy(of template: String, named name: String) async throws -> UUID {
        let template = try findTemplate(template)
        guard let source = templates.bundle(of: template) else { throw Self.missingFiles(of: template) }
        let alias = reserveAlias(for: name)
        defer { releaseAlias(alias) }
        var configuration = template.machineConfiguration(name: name, sshAlias: alias)
        configuration.isRunnerCopy = true
        // A job gets nothing of this Mac, whatever the machine shared that the template was made from.
        configuration.sharedFolders = []
        configuration.clipboard.isShared = false
        configuration.removableImages = []
        configuration.usb = USBConfiguration()
        configuration.audio.inputEnabled = false
        return try await templates.whileUsing(template) {
            try await makeCopy(of: source, configuration: configuration, in: nil, requiresCopyOnWrite: true)
        }.id
    }

    private func runnerCopy(_ id: UUID) throws -> VirtualMachine {
        guard let machine = library.machine(id: id), machine.configuration.isRunnerCopy else { throw RunnerProblem("it was deleted") }
        return machine
    }

    func startRunnerCopy(_ id: UUID) async throws {
        let machine = try runnerCopy(id)
        await machine.start()
        try Task.checkCancellation()
        if (machine.startFailure as? VZError)?.code == .virtualMachineLimitExceeded {
            throw RunnerMustWait(reason: "macOS runs no more macOS guests at once")
        }
        if let error = machine.lastError, !machine.state.isActive { throw RunnerProblem(error.message) }
        try await stoppingWhenCancelled(machine) {
            let deadline = ContinuousClock.now + .seconds(600)
            let problem = await waitUntilReady(machine, timeout: .seconds(600))
            try Task.checkCancellation()
            if let problem, ContinuousClock.now < deadline { throw RunnerProblem(problem) }
            let isReady = problem == nil ? try await hasSetItselfUp(machine, by: deadline) : false
            guard isReady else {
                throw RunnerProblem("it wasn't ready after ten minutes. A machine made from its template shows why")
            }
        }
    }

    /// Waiting for a guest, or for a command in it, ends when the machine does. So a copy that is called
    /// off meanwhile is stopped, and nobody waits for the rest.
    private func stoppingWhenCancelled(_ machine: VirtualMachine, _ operation: () async throws -> Void) async throws {
        try await withTaskCancellationHandler(operation: operation) {
            Task { @MainActor in await machine.forceStop() }
        }
    }

    /// Waits until a Linux copy has gone through its first-boot setup again. Its guest tools answer before
    /// that, and the setup then installs them anew, which cuts off every command that is running.
    private func hasSetItselfUp(_ machine: VirtualMachine, by deadline: ContinuousClock.Instant) async throws -> Bool {
        guard machine.configuration.os.family == .linux, machine.configuration.installation.attachesSeedImage else { return true }
        // How the setup went is the template's business. What the job needs is that it is over.
        let wait = "command -v cloud-init > /dev/null && cloud-init status --wait > /dev/null; exit 0"
        while ContinuousClock.now < deadline {
            // This one may be cut off as well, and is run again then.
            let patience = (deadline - .now) / .seconds(1)
            if (try? await machine.collect(.exec(Self.runnerCommand(["/bin/sh", "-c", wait], in: machine)), patience: patience)) != nil { return true }
            guard machine.state == .running else { throw RunnerProblem("it stopped while it was starting") }
            try await Task.sleep(for: .milliseconds(500))
        }
        return false
    }

    func deleteRunnerCopy(_ id: UUID) async throws {
        guard let machine = library.machine(id: id) else { return }
        guard machine.configuration.isRunnerCopy else { throw Self.notARunnerCopy(machine) }
        let place = machine.bundle.url
        // A guest that is just starting or restarting comes up once more, and is stopped then.
        while machine.state.isActive || machine.isRestartPending || machine.activity != nil {
            await machine.forceStop()
            guard machine.state.isActive || machine.isRestartPending || machine.activity != nil else { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        try await onceReleased {
            // Someone may have moved it while it ran. The library looks into that once it has stopped, and
            // can only take the mark off it when its files are released.
            let isMissing = !FileManager.default.fileExists(atPath: place.path)
            if isMissing { library.load() }
            guard machine.bundle.url.path == place.path else { throw RunnerProblem("it was moved, so it stays") }
            if isMissing, library.machine(id: id) != nil { throw PackageOwnership.Problem.inUse }
            try deleteRunnerCopy(machine)
        }
    }

    /// Does something with the files of a machine that has just stopped. QEMU keeps its folder until its
    /// process is gone, shortly after the machine shows as stopped. Nothing says when, so this tries every
    /// 100 ms, for 30 seconds at most.
    func onceReleased(_ operation: () throws -> Void) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while true {
            do {
                return try operation()
            } catch PackageOwnership.Problem.inUse where ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// Deletes a machine that a daemon before this one made for a GitHub job and didn't get to delete.
    /// Only the mark in its configuration counts. Any other machine stays, whatever it is called.
    func removeLeftoverRunnerCopy(_ machine: VirtualMachine) {
        guard machine.configuration.isRunnerCopy else { return }
        do {
            try deleteRunnerCopy(machine)
        } catch {
            machine.lastError = VMErrorInfo(title: "Couldn't delete “\(machine.name)”", message: error.localizedDescription)
        }
    }

    /// Deletes a copy with its files. It never goes to the Trash: it would only fill the disk there.
    func deleteRunnerCopy(_ machine: VirtualMachine) throws {
        guard machine.configuration.isRunnerCopy else { throw Self.notARunnerCopy(machine) }
        let alias = machine.configuration.ssh.alias
        try library.remove(machine, movingToTrash: false)
        if !alias.isEmpty {
            sshWriter.forgetHostKey(for: alias)
        }
    }

    private static func notARunnerCopy(_ machine: VirtualMachine) -> VMError {
        .invalidConfiguration("“\(machine.name)” wasn't made for a GitHub job.")
    }

    // MARK: In a copy

    func runnerClock(in id: UUID) async throws -> Date {
        let machine = try runnerCopy(id)
        let arguments = machine.configuration.os.family == .windows
            ? Self.powerShell + ["-Command", "[DateTimeOffset]::UtcNow.ToUnixTimeSeconds()"] : ["/bin/date", "+%s"]
        let said = try await machine.collect(.exec(Self.runnerCommand(arguments, in: machine)), patience: 60)
        guard let seconds = TimeInterval(String(decoding: said, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw RunnerProblem("it doesn't say what time it is")
        }
        return Date(timeIntervalSince1970: seconds)
    }

    func setRunnerClock(in id: UUID) async {
        _ = await library.machine(id: id)?.agent.setClock()
    }

    /// In the home folder of the account that the runner runs as.
    private static let runnerFolder = "swiftvm-runner"
    static let powerShell = ["powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass"]

    /// A command that runs as the template's account.
    private static func runnerCommand(_ arguments: [String], in machine: VirtualMachine) -> GuestJob.Exec {
        let user = machine.configuration.ssh.user
        return GuestJob.Exec(arguments: arguments, user: user.isEmpty ? nil : user)
    }

    /// A command that runs one of ``RunnerScripts``, by its name without the kind.
    private static func runnerScript(_ name: String, _ arguments: [String] = [], in machine: VirtualMachine) -> GuestJob.Exec {
        runnerCommand(machine.configuration.os.family == .windows
            ? powerShell + ["-File", "\(runnerFolder)\\\(name).ps1"] + arguments
            : ["/bin/bash", "\(runnerFolder)/\(name).sh"] + arguments, in: machine)
    }

    func fetchRunner(_ package: RemoteImage) async throws -> URL {
        // In a folder of its own, since what is deleted there below is only ever what was downloaded here.
        var downloader = downloader
        downloader.cacheDirectory.append(path: "GitHub Runner", directoryHint: .isDirectory)
        let file = try await downloader.fetch(package) { _ in }
        await Task.detached {
            // `actions-runner-linux-arm64-2.330.0.tar.gz`: all but the version stays the same.
            let system = file.lastPathComponent.split(separator: "-").prefix(4).joined(separator: "-") + "-"
            let files = (try? FileManager.default.contentsOfDirectory(at: file.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? []
            for old in files where old.lastPathComponent.hasPrefix(system) && !old.lastPathComponent.hasPrefix(file.lastPathComponent) {
                // One that stays takes some space, and is tried again after the next download.
                try? FileManager.default.removeItem(at: old)
            }
        }.value
        return file
    }

    func installRunner(_ package: URL, in id: UUID) async throws {
        let machine = try runnerCopy(id)
        let files = try [package] + RunnerScripts.files(for: machine.configuration.os.family)
        let (folder, name) = (Self.runnerFolder, package.lastPathComponent)
        try await stoppingWhenCancelled(machine) {
            if machine.configuration.os.family == .windows {
                _ = try await machine.collect(.exec(Self.runnerCommand(["cmd.exe", "/c", "mkdir", folder], in: machine)), patience: 60)
                try await machine.send(files, to: Self.runnerCommand(["tar.exe", "-xf", "-", "-C", folder], in: machine))
                _ = try await machine.collect(.exec(Self.runnerScript("runner-prepare", [name], in: machine)), patience: 600)
            } else {
                let unpack = #"mkdir -p "$1/runner" && cd "$1" && tar --no-same-owner -xf - && tar -xzf "$2" -C runner && rm "$2""#
                try await machine.send(files, to: Self.runnerCommand(["/bin/sh", "-c", unpack, "swiftvm-runner", folder, name], in: machine))
                // Root has a home folder of its own.
                let place = try await machine.collect(.exec(Self.runnerCommand(["/bin/sh", "-c", #"cd "$1" && pwd -P"#, "swiftvm-runner", folder], in: machine)))
                let script = String(decoding: place, as: UTF8.self).trimmingCharacters(in: .newlines) + "/runner-prepare.sh"
                // It may have to install what the runner needs.
                _ = try await machine.collect(.exec(.init(arguments: ["/bin/sh", script], user: "root")), patience: 600)
            }
        }
    }

    func openRunnerHold(in id: UUID) async throws -> RunnerCommand {
        let machine = try runnerCopy(id)
        return try await RunnerCommand(over: machine.openJob(.exec(Self.runnerScript("runner-hold", in: machine))))
    }

    func openRunner(in id: UUID, configuration: String) async throws -> RunnerCommand {
        let machine = try runnerCopy(id)
        let log = RunnerLog(file: libraryOwnership.directory.appending(path: "logs/runners/\(machine.name).log"))
        let command = try await RunnerCommand(over: machine.openJob(.exec(Self.runnerScript("runner-start", in: machine))), log: log)
        command.send(configuration)
        return command
    }

    // MARK: Requests

    /// Adds a repository to those that are served in the background, or removes one.
    func changeRunners(_ request: ControlRequest) async throws -> ControlResponse {
        guard let runner = request.runner, let repository = runner.repositories.first, runner.repositories.count == 1 else {
            return .failure("Name one repository.")
        }
        guard request.command == .addRunner else {
            let isRunning = try await runners.remove(repository.name)
            return ControlResponse(ok: true, note: isRunning ? "The job that is running finishes first." : nil)
        }
        let labels = try await runners.add(repository, token: runner.token).labels
        return ControlResponse(ok: true, note: "Serving \(repository.name) from now on, also after you log in again: \(labels.joined(separator: ", "))")
    }

    /// Serves the repositories for as long as the tool is connected. Returns once it has hung up.
    func serveRunners(_ request: RunnerRequest, connection: Int32) async {
        // Writing waits for the tool to read.
        let output = DispatchQueue(label: "SwiftVM runner events")
        let session = runners.serve(request) { event in
            output.async {
                if let line = try? JSONEncoder().encode(event) { try? ControlSocket.writeLine(line, to: connection) }
                // The tool hangs up once it has read how it ended.
                if event.ended != nil { shutdown(connection, SHUT_WR) }
            }
        }
        // Waiting for what the tool says holds a thread, not the main actor.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Thread.detachNewThread {
                while let line = ControlSocket.readLine(from: connection) {
                    guard (try? JSONDecoder().decode(RunnerInstruction.self, from: line))?.finish == true else { continue }
                    Task { @MainActor in self.runners.finish(session) }
                }
                continuation.resume()
            }
        }
        runners.hangUp(session)
        // The connection is closed after this returns; nothing may be written to its number any more.
        await withCheckedContinuation { continuation in output.async { continuation.resume() } }
    }
}
