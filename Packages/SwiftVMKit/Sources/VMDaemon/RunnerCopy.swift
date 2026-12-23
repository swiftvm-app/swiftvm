import Foundation
import Installers
import Observation
import SwiftVMProtocol

/// What a new copy finds on this Mac.
struct RunnerResources {
    /// Memory that guests may still take, in bytes.
    var freeMemory: UInt64
    /// The macOS guests that are up, the person's too.
    var macOSGuests: Int
    /// Whether machines may start at all. They may not while SwiftVM quits.
    var allowsStarting = true
}

/// A script that runs in a copy.
struct RunnerCommand: Sendable {
    /// What it prints, line by line. It ends when the script does, and when the copy is gone.
    let lines: AsyncStream<String>
    /// Writes a line to its input.
    let send: @Sendable (String) -> Void
}

/// A copy can't start just now, through no fault of its own.
struct RunnerMustWait: Error {
    var reason: String
}

/// What the runners need of the machines. ``MachineHost`` has it, and the tests have a stand-in.
///
/// Whatever takes time here ends soon after its task is cancelled.
@MainActor
protocol RunnerMachines: AnyObject {
    var runnerResources: RunnerResources { get }
    /// Free space on the disk that copies are made on, in bytes. `nil` if it can't be told.
    func freeRunnerDisk() async -> UInt64?
    /// The memory of a copy of `template` in bytes. Throws with what keeps the template from being used
    /// for the jobs of `family`.
    func checkRunnerTemplate(_ template: String, for family: GuestFamily) throws -> UInt64
    /// Throws if a copy of `template` wouldn't share its disk space, and so take long and a lot of it.
    func checkRunnerDisk(of template: String) async throws
    /// Downloads GitHub's runner, unless it is here already.
    func fetchRunner(_ package: RemoteImage) async throws -> URL
    /// Makes a machine that is marked as a runner's, and shares nothing with this Mac.
    func makeRunnerCopy(of template: String, named name: String) async throws -> UUID
    /// Starts a copy and returns once commands run in it. Throws ``RunnerMustWait`` if macOS runs no more.
    func startRunnerCopy(_ id: UUID) async throws
    func runnerClock(in id: UUID) async throws -> Date
    func setRunnerClock(in id: UUID) async
    /// Puts the runner and SwiftVM's scripts into the copy.
    func installRunner(_ package: URL, in id: UUID) async throws
    func openRunnerHold(in id: UUID) async throws -> RunnerCommand
    /// - Parameter configuration: What GitHub gave the runner to say who it is. It goes to the script's input.
    func openRunner(in id: UUID, configuration: String) async throws -> RunnerCommand
    /// Cuts the copy's power and deletes it. Throws ``RunnerProblem`` if it is someone's own by now.
    func deleteRunnerCopy(_ id: UUID) async throws
}

/// One copy of a template: made for a job, given one by GitHub, and deleted.
@MainActor @Observable
final class RunnerCopy {
    enum Ending: Equatable {
        /// Its job is over, however it went.
        case finished
        /// It got no job, and none is left for it.
        case unneeded
        /// It got one that may not run here.
        case refused(String)
        /// It was ended from this side while it was at work.
        case calledOff(String)
        case mustWait(String)
        case failed(String)
    }

    enum Stage {
        case preparing
        /// GitHub knows it and can give it a job any time.
        case registered
        /// It has a job, which may run.
        case running
    }

    let name: String
    let family: GuestFamily
    let source: RunnerSource
    /// The job it was made for. GitHub may give it another one.
    let wanted: RunnerJob
    private let machines: any RunnerMachines
    private let time: RunnerTime

    private(set) var stage = Stage.preparing
    /// Whether its machine is among those that are up. Until then its memory has to be counted apart.
    private(set) var hasStarted = false
    /// Its number on GitHub.
    private(set) var runner: Int?
    /// The run it says its job belongs to.
    private(set) var runID: Int?
    private var machine: UUID?
    /// The template it was made from, as the settings named it then.
    private var template: String?
    private var jobName: String?
    /// The job it has. Until GitHub shows one on it, the one it was made for.
    private(set) var jobID: Int
    /// The setting that kept its job from running.
    private var refusal: RunnerRefusal?
    private var task: Task<Ending, Never>?
    private var calledOff: Ending?

    /// How often in a row GitHub had no job left for it.
    @ObservationIgnored private var looksWithoutJob = 0
    /// Since when GitHub shows a job on it that it hasn't asked about.
    @ObservationIgnored private var unaskedSince: ContinuousClock.Instant?
    /// Since when GitHub shows its job as over.
    @ObservationIgnored private var overSince: ContinuousClock.Instant?

    init(for job: RunnerJob, family: GuestFamily, source: RunnerSource, machines: any RunnerMachines, time: RunnerTime) {
        name = "swiftvm-\(RunnerSource.word(for: family))-" + String(format: "%06x", Int.random(in: 0..<1 << 24))
        self.family = family
        self.source = source
        wanted = job
        jobID = job.id
        self.machines = machines
        self.time = time
    }

    /// What the app and `swiftvm runner status` show of it.
    var summary: RunnerSnapshot.Job {
        .init(name: jobName ?? wanted.shownName, copy: name, isRunning: stage == .running)
    }

    /// Whether the settings name another template by now, or none.
    var isOutdated: Bool { template != source.settings.templates[family.rawValue] }

    // MARK: From making to deleting

    func start(whenOver: @escaping @MainActor (RunnerCopy, Ending) -> Void) {
        task = Task {
            source.report("\(wanted.shownName): starting \(name)")
            let result: Ending
            do {
                result = try await work()
            } catch let error as RunnerMustWait {
                result = .mustWait(error.reason)
            } catch let error as RunnerGitHubError where error.isAboutGitHub {
                // Another copy would fare no better until GitHub answers. A token that is refused is
                // counted when GitHub is asked next, which is as soon as this copy is gone. A copy that was
                // called off may have asked with a token that has been replaced since.
                if error != .signInRefused, calledOff == nil { source.failed(error, now: time.now()) }
                result = .mustWait(error.localizedDescription)
            } catch {
                result = .failed(Self.clause(error))
            }
            let ending = calledOff ?? result
            // A task of its own: calling the copy off must not call off its deletion.
            await Task { await cleanUp(after: ending) }.value
            whenOver(self, ending)
            return ending
        }
    }

    /// Ends the copy, whatever it is doing. It is deleted by the time ``waitUntilDeleted()`` returns.
    func end(_ ending: Ending) {
        guard calledOff == nil else { return }
        calledOff = ending
        task?.cancel()
    }

    func waitUntilDeleted() async {
        _ = await task?.value
    }

    private func work() async throws -> Ending {
        let package = try await machines.fetchRunner(source.github.package(for: family))
        try Task.checkCancellation()
        guard let template = source.settings.templates[family.rawValue] else { throw RunnerProblem("no template is named for it") }
        self.template = template
        let machine = try await machines.makeRunnerCopy(of: template, named: name)
        self.machine = machine
        try Task.checkCancellation()
        hasStarted = true
        try await machines.startRunnerCopy(machine)
        // GitHub refuses a runner whose clock is wrong, with a message that doesn't say so.
        if try await isClockWrong(in: machine) {
            await machines.setRunnerClock(in: machine)
            guard try await !isClockWrong(in: machine) else { throw RunnerProblem("its clock is wrong and can't be set") }
        }
        try await machines.installRunner(package, in: machine)
        let hold = try await machines.openRunnerHold(in: machine)
        guard await Self.nextLine(of: hold) == "ready" else { throw RunnerProblem("it can't hold a job") }

        // All of this took a while. From the moment GitHub knows the runner it can give it any job that asks
        // for its labels, so it isn't told of one that nothing is left for.
        guard try await source.hasJob(for: family) else { return .unneeded }
        try Task.checkCancellation()
        let registration = try await source.github.register(name: name, labels: [RunnerSource.label(for: family)])
        runner = registration.runner.id
        stage = .registered
        try Task.checkCancellation()
        let command = try await machines.openRunner(in: machine, configuration: registration.configuration)
        return try await withThrowingTaskGroup(of: Ending?.self) { group in
            defer { group.cancelAll() }
            group.addTask { await self.answer(hold) }
            group.addTask { await self.follow(command) }
            while let ending = try await group.next() {
                if let ending { return ending }
            }
            return .finished
        }
    }

    private func isClockWrong(in machine: UUID) async throws -> Bool {
        try await abs(machines.runnerClock(in: machine).timeIntervalSinceNow) > 60
    }

    /// Waits for the copy to ask whether its job may run, and answers. Returns how the copy ends, or `nil`
    /// if the job runs.
    private func answer(_ hold: RunnerCommand) async -> Ending? {
        guard let line = await Self.nextLine(of: hold) else { return .failed("it no longer holds its job") }
        let parts = line.split(separator: " ")
        runID = parts.count == 2 && parts[0] == "run" ? Int(parts[1]) : nil
        var settings: RunnerRepository
        var decision: RunnerHold.Decision
        repeat {
            // Whoever changes the settings while GitHub is asked means this job too.
            settings = source.settings
            decision = await RunnerHold.decide(runID: runID, runner: name, repository: settings, github: source.github, time: time)
        } while decision == .go && settings != source.settings
        switch decision {
        case .refuse(let refusal):
            self.refusal = refusal
            return .refused(refusal.explanation)
        case .stop(let reason):
            return .refused(reason)
        case .go:
            guard calledOff == nil else { return .unneeded }
            stage = .running
            hold.send("go")
            if let runID, let jobs = try? await source.github.jobs(ofRun: runID) { notice(jobs.first { $0.runnerName == name }) }
            return nil
        }
    }

    /// Waits for the runner to end, which it does after its job.
    private func follow(_ command: RunnerCommand) async -> Ending {
        for await _ in command.lines {}
        return stage == .running ? .finished : .failed("its runner ended without a job. What it printed is in logs/runners/\(name).log in SwiftVM's folder")
    }

    private static func nextLine(of command: RunnerCommand) async -> String? {
        for await line in command.lines { return line }
        return nil
    }

    /// What went wrong, for the middle of a sentence. Most errors end theirs.
    private static func clause(_ error: any Error) -> String {
        let text = error.localizedDescription
        return text.hasSuffix(".") ? String(text.dropLast()) : text
    }

    private func cleanUp(after ending: Ending) async {
        var problem: String?
        if let machine {
            do {
                try await machines.deleteRunnerCopy(machine)
            } catch let error as RunnerProblem {
                problem = "\(name) isn't deleted: \(error.localizedDescription)"
            } catch {
                problem = "\(name) couldn't be deleted: \(Self.clause(error)). SwiftVM tries again when it next starts"
            }
        }
        // Not to be found is fine: GitHub forgets a runner after its job. One it still takes for busy goes
        // by itself later on.
        if let runner { _ = try? await source.github.remove(runner: runner) }
        if case .refused = ending, let runID, let jobs = try? await source.github.jobs(ofRun: runID) {
            jobName = jobs.first { $0.runnerName == name }?.shownName
        }
        let job = jobName ?? wanted.shownName
        let gone = problem == nil && machine != nil ? ". \(name) is deleted" : ""
        switch ending {
        case .finished: source.report("\(job): finished\(gone)")
        case .unneeded: source.report("\(name) got no job\(gone.isEmpty ? "" : " and is deleted")")
        case .refused(let reason): source.report("\(jobName ?? "A job"): stopped before any of it ran: \(reason)\(gone)")
        case .calledOff(let reason): source.report("\(job): ended, because \(reason)\(gone)", isProblem: true)
        case .mustWait(let reason): source.report("\(job): waits, because \(reason)\(gone)")
        case .failed(let reason): source.report("\(job): \(name) didn't work out: \(reason)\(gone)", isProblem: true)
        }
        if let refusal { source.holdBack(jobName ?? "A job", because: refusal) }
        if let problem { source.report(problem, isProblem: true) }
    }

    // MARK: What GitHub shows

    /// Takes in what GitHub shows of the copy now.
    ///
    /// - Parameters:
    ///   - job: The job it shows on it.
    ///   - hasWork: Whether a job waits that a copy like this one may run.
    ///   - isFinishing: Whether no more jobs are wanted.
    func look(at job: RunnerJob?, hasWork: Bool, isFinishing: Bool) async {
        notice(job)
        switch stage {
        case .preparing:
            if isFinishing { end(.unneeded) }
        case .registered:
            if let job {
                looksWithoutJob = 0
                unaskedSince = unaskedSince ?? time.now()
                // The job runs without having been held, or the copy can't be heard.
                if job.status != "queued", runID == nil, source.settings.checksRuns, let unaskedSince, time.now() - unaskedSince >= RunnerHold.patience {
                    jobName = job.shownName
                    end(.calledOff("it didn't ask whether it may run"))
                }
            } else {
                looksWithoutJob = hasWork ? 0 : looksWithoutJob + 1
                if isFinishing || isOutdated || looksWithoutJob >= 2 { await endUnlessBusy() }
            }
        case .running:
            // Only a run that is over can be deleted. A job that GitHub has shown, and shows no more, is too.
            let isOver = job.map { $0.status == "completed" } ?? (jobName != nil)
            guard isOver else { return overSince = nil }
            overSince = overSince ?? time.now()
            if let overSince, time.now() - overSince >= .seconds(300) { end(.finished) }
        }
    }

    /// Ends a copy that waits for a job. GitHub is asked to forget its runner first: if it says no, the
    /// runner has just been given one.
    func endUnlessBusy() async {
        guard let runner, (try? await source.github.remove(runner: runner)) == true, stage == .registered else { return }
        end(.unneeded)
    }

    private func notice(_ job: RunnerJob?) {
        guard let job, stage == .running, jobName == nil else { return }
        (jobName, jobID) = (job.shownName, job.id)
        source.report("\(job.shownName): running in \(name)")
    }
}

/// Why a copy came to nothing.
struct RunnerProblem: Error, LocalizedError {
    var errorDescription: String?

    init(_ reason: String) {
        errorDescription = reason
    }
}
