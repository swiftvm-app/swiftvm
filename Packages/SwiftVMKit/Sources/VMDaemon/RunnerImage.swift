import Foundation
import Installers
import Observation
import SwiftVMProtocol
import VMCore

/// Builds the templates that GitHub jobs run in copies of: `runner-linux` and so on.
///
/// Each is a new machine that a script sets up. It is saved as a template once everything has worked, and
/// then deleted. When something doesn't work the machine stays, for whoever wants to look into it.
@MainActor @Observable
final class RunnerImages {
    /// Makes the machine for an image, sets it up and shuts it down. Says what it is doing through `step`.
    typealias Prepare = @MainActor (_ family: GuestFamily, _ name: String, _ step: (String) -> Void) async throws -> VirtualMachine

    @ObservationIgnored private unowned let host: MachineHost
    @ObservationIgnored private let prepare: Prepare
    private var images: [GuestFamily: RunnerSnapshot.Image] = [:]

    init(host: MachineHost, prepare: Prepare? = nil) {
        self.host = host
        self.prepare = prepare ?? { [unowned host] in try await host.prepareRunnerImage(of: $0, named: $1, step: $2) }
    }

    /// Those that are being built, and those that couldn't be.
    var shown: [RunnerSnapshot.Image] { GuestFamily.allCases.compactMap { images[$0] } }

    /// Starts building an image. ``shown`` has it until its template is there.
    func build(_ request: RunnerImageRequest) throws {
        guard let family = GuestFamily(rawValue: request.system), family == .linux else {
            throw RunnerProblem("SwiftVM has no image for GitHub jobs of “\(request.system)”")
        }
        guard !host.isQuittingUnattended, !host.isClosingDown else { throw RunnerProblem("SwiftVM is quitting") }
        let name = "runner-\(RunnerSource.word(for: family))"
        if let image = images[family], image.problem == nil { throw RunnerProblem("“\(name)” is being built already") }
        host.templates.load()
        let replaces = request.replaces == true
        guard replaces || !host.templates.isNameTaken(name) else {
            throw RunnerProblem("There is a template named “\(name)” already. Build a new one with --replace")
        }
        let machine = "\(name)-image"
        guard !host.isNameTaken(machine) else {
            throw RunnerProblem("A virtual machine named “\(machine)” is there, perhaps from an earlier build. Delete it first: `swiftvm delete \(machine)`")
        }
        images[family] = .init(system: family.rawValue, machine: machine, step: "Creating the machine")
        Task {
            do {
                try await build(family, named: name, in: machine, replaces: replaces)
                images[family] = nil
            } catch {
                images[family]?.problem = problem(error, in: machine)
            }
        }
    }

    private func build(_ family: GuestFamily, named name: String, in machineName: String, replaces: Bool) async throws {
        let machine = try await prepare(family, machineName) { images[family]?.step = $0 }
        images[family]?.step = "Saving the template"
        let old = replaces ? host.templates.templates.first { $0.name.lowercased() == name } : nil
        // Until the new one is whole, jobs go on in copies of the old one.
        let new = try await host.templates.save(machine, named: old == nil ? name : host.templates.availableName(from: name))
        if let old {
            do {
                try await remove(old)
            } catch {
                try host.templates.remove(new, movingToTrash: false)
                throw error
            }
            try host.templates.rename(new, to: name)
        }
        try host.library.remove(machine, movingToTrash: false)
        host.sshWriter.forgetHostKey(for: machine.configuration.ssh.alias)
    }

    /// Deletes the template that was replaced, once no machine is being made from it. Nothing says when that
    /// is, so this looks every 100 ms, for a minute at most. It goes where deleted machines go, as someone
    /// may have made it by hand.
    private func remove(_ template: VMTemplate) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while true {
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

    func prepareRunnerImage(of family: GuestFamily, named name: String, step: (String) -> Void) async throws -> VirtualMachine {
        // Nobody needs to know it, and it is locked at the end: copies share a network, where one job could
        // sign in to another one's copy with it.
        let password = UUID().uuidString
        let machine = try await createRunnerMachine(of: family, named: name, password: password)
        step("Starting \(family.displayName) for the first time")
        await machine.start()
        if let error = machine.lastError, !machine.state.isActive { throw RunnerProblem(error.message) }
        if let problem = await waitUntilReady(machine, timeout: .seconds(3600)) { throw try whyItEnded(machine, or: problem) }
        do {
            step("Installing what jobs need")
            try await setUpRunnerImage(in: machine)
        } catch {
            throw try whyItEnded(machine, or: error.localizedDescription)
        }
        step("Shutting down")
        await shutDown(machine)
        guard await waitForState(of: machine, timeout: .seconds(180), where: { $0 == .stopped }) else {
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

    private func createRunnerMachine(of family: GuestFamily, named name: String, password: String) async throws -> VirtualMachine {
        guard let distribution = DistributionCatalog.quickCreate.first(where: { $0.id == "ubuntu-24.04" }),
              let docker = SetupScriptCatalog.builtIn.first(where: { $0.id == "docker" })
        else { throw RunnerProblem("the image's system is missing from this copy of SwiftVM") }
        let request = LinuxQuickCreateRequest(
            name: name, distribution: distribution, cpuCount: HostResources.recommendedCPUCount(for: family),
            memorySize: HostResources.recommendedMemorySize(for: family), diskCapacity: HostResources.recommendedDiskCapacity(for: family),
            // Jobs can read who the account belongs to.
            userName: Self.runnerAccount, fullName: "", password: password, installsSSHKey: false, rosetta: false, setupScripts: [docker]
        )
        let result: Result<VirtualMachine, any Error> = await withCheckedContinuation { continuation in
            create(request).onFinish = { continuation.resume(returning: $0) }
        }
        // The build tells why, and a row that stays would keep the name from the next one.
        dismissFailedCreations(named: name)
        return try result.get()
    }

    /// Runs the image's script in the guest, as root.
    private func setUpRunnerImage(in machine: VirtualMachine) async throws {
        let script = try RunnerScripts.image(for: machine.configuration.os.family)
        let folder = "/var/tmp/swiftvm-runner-image"
        try await machine.send([script], to: .init(
            arguments: ["/bin/sh", "-c", #"mkdir "$1" && tar --no-same-owner -xf - -C "$1""#, "swiftvm-runner", folder], user: "root"
        ))
        let run = #"sh "$1/$2" "$3" && rm -r "$1""#
        _ = try await machine.collect(.exec(.init(
            arguments: ["/bin/sh", "-c", run, "swiftvm-runner", folder, script.lastPathComponent, Self.runnerAccount], user: "root"
        )), patience: 3600)
    }

    /// Takes the account out of what sets up the system, which every copy carries.
    private func forgetRunnerAccount(of machine: VirtualMachine) async throws {
        let (seed, name) = (machine.bundle.seedImageURL, machine.configuration.ssh.alias)
        let macAddress = machine.configuration.networkInterfaces.first?.macAddress
        try await Task.detached { try CloudInitSeed.reissue(at: seed, hostName: name, macAddress: macAddress) }.value
    }
}
