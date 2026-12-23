import Foundation
import SwiftVMProtocol

/// A repository that is being served, and what is known of its jobs.
@MainActor
final class RunnerSource {
    let settings: RunnerRepository
    let github: RunnerGitHub
    let session: RunnerSession

    /// The jobs that wait for a copy, oldest first.
    fileprivate(set) var queue: [(family: GuestFamily, job: RunnerJob)] = []
    /// How many copies came to nothing for a job.
    fileprivate var tries: [Int: Int] = [:]
    /// The jobs that were named because a setting holds them back.
    private var named: Set<Int> = []
    /// Why the next job waits, as it was last said.
    fileprivate var saidToWait: String?

    fileprivate var isPolling = false
    /// GitHub isn't asked before this.
    fileprivate var nextPoll: ContinuousClock.Instant?
    private var pause = Duration.seconds(15)
    private var problem: RunnerGitHubError?

    init(settings: RunnerRepository, github: RunnerGitHub, session: RunnerSession) {
        self.settings = settings
        self.github = github
        self.session = session
    }

    func report(_ message: String, isProblem: Bool = false) {
        session.report((session.sources.count > 1 ? "\(settings.name) " : "") + message, isProblem: isProblem)
    }

    // MARK: Labels

    static func word(for family: GuestFamily) -> String {
        family.rawValue.lowercased()
    }

    /// What a job can ask for to run in a copy of this system. The first is the one it has to ask for.
    static func labels(for family: GuestFamily) -> [String] {
        ["swiftvm-\(word(for: family))", "self-hosted", "ARM64", family.displayName]
    }

    /// The system whose copies have everything a job asks for. GitHub doesn't tell upper from lower case.
    private func family(for labels: [String]) -> GuestFamily? {
        let asked = Set(labels.map { $0.lowercased() })
        return GuestFamily.allCases.first { family in
            let offered = Self.labels(for: family).map { $0.lowercased() }
            return settings.templates[family.rawValue] != nil && asked.contains(offered[0]) && asked.isSubset(of: offered)
        }
    }

    // MARK: Jobs

    fileprivate func take(_ open: [(run: RunnerRun, job: RunnerJob)], visibility: RunnerVisibility) {
        let known = Set(open.map(\.job.id))
        named.formIntersection(known)
        tries = tries.filter { known.contains($0.key) }
        queue = []
        for (run, job) in open where job.status == "queued" {
            guard let family = family(for: job.labels) else { continue }
            if let refusal = settings.refusal(of: run, visibility: visibility) {
                if named.insert(job.id).inserted { report("\(job.shownName): not run, because \(refusal.explanation)") }
            } else if tries[job.id, default: 0] < RunnerService.triesForAJob {
                queue.append((family, job))
            }
        }
        // GitHub numbers jobs as they come.
        queue.sort { $0.job.id < $1.job.id }
    }

    /// Asks GitHub anew whether a job waits that a copy of `family` may run.
    func hasJob(for family: GuestFamily) async throws -> Bool {
        let open = try await github.openJobs()
        try await take(open, visibility: github.visibility())
        return queue.contains { $0.family == family }
    }

    // MARK: Trouble

    fileprivate func recovered() {
        if problem != nil { report("GitHub answers again") }
        (problem, nextPoll, pause) = (nil, nil, .seconds(15))
    }

    /// Waits longer each time, and says once what is wrong. The jobs that waited may be gone by the time
    /// GitHub answers again.
    func failed(_ error: RunnerGitHubError, now: ContinuousClock.Instant) {
        let isNews = switch (problem, error) {
        case (.unreachable, .unreachable), (.refused, .refused), (.rateLimited, .rateLimited): false
        default: problem != error
        }
        problem = error
        queue = []
        switch error {
        case .rateLimited(let time):
            nextPoll = now + time
        case .noAccess, .signInRefused:
            nextPoll = now + .seconds(300)
        case .unreachable, .noPackage, .refused:
            nextPoll = now + pause
            pause = min(pause * 2, .seconds(300))
        }
        if isNews { report(error.localizedDescription, isProblem: true) }
    }
}

/// What one `swiftvm runner serve` asked for, for as long as it is connected.
@MainActor
final class RunnerSession {
    fileprivate(set) var sources: [RunnerSource] = []
    private let send: (RunnerEvent) -> Void
    /// No new jobs are taken.
    fileprivate(set) var isFinishing = false
    /// GitHub doesn't take the token any more, so there is nothing left to ask it.
    fileprivate var isSignedOut = false
    fileprivate var hasEnded = false
    fileprivate var loop: Task<Void, Never>?

    fileprivate init(send: @escaping (RunnerEvent) -> Void) {
        self.send = send
    }

    func report(_ message: String, isProblem: Bool = false) {
        guard !hasEnded else { return }
        send(RunnerEvent(message: message, isProblem: isProblem ? true : nil))
    }

    fileprivate func end(_ status: Int32, _ message: String) {
        guard !hasEnded else { return }
        hasEnded = true
        loop?.cancel()
        // They hold on to the session, for as long as a copy of theirs is still being deleted.
        sources = []
        send(RunnerEvent(message: message, isProblem: status == 0 ? nil : true, ended: status))
    }
}

/// Runs the GitHub Actions jobs of repositories, each in a copy of a template that is deleted afterwards.
///
/// Every 15 seconds it asks GitHub for the jobs that wait, for as long as there is a session. Without
/// one it does nothing.
@MainActor
final class RunnerService {
    /// How many copies may come to nothing before a job is left alone.
    static let triesForAJob = 3
    private static let gigabyte: UInt64 = 1_000_000_000
    /// A job fills its copy's disk, and the copy is on the same disk as the person's machines.
    private static let diskToStart = 30 * gigabyte
    private static let diskToGoOn = 5 * gigabyte
    /// macOS runs no more macOS guests than this at once.
    private static let macOSGuestLimit = 2

    private unowned let machines: any RunnerMachines
    private let time: RunnerTime
    private let connect: (_ repository: String, _ token: String) -> RunnerGitHub
    private(set) var sessions: [RunnerSession] = []
    private(set) var copies: [RunnerCopy] = [] {
        didSet { keepAwake() }
    }
    /// macOS wouldn't start a copy of this system. It isn't asked again before this.
    private var pausedUntil: [GuestFamily: ContinuousClock.Instant] = [:]
    private var activity: (any NSObjectProtocol)?

    init(
        machines: any RunnerMachines, time: RunnerTime = RunnerTime(),
        connect: @escaping (_ repository: String, _ token: String) -> RunnerGitHub = {
            RunnerGitHub(repository: $0, token: $1, send: RunnerGitHubSession.send)
        }
    ) {
        self.machines = machines
        self.time = time
        self.connect = connect
    }

    var isServing: Bool { !sessions.isEmpty || !copies.isEmpty }

    // MARK: Sessions

    /// Serves the repositories until the session is finished or hung up on. What happens goes to
    /// `report`, whose last event says how it ended.
    func serve(_ request: RunnerRequest, report: @escaping (RunnerEvent) -> Void) -> RunnerSession {
        let session = RunnerSession(send: report)
        sessions.append(session)
        session.loop = Task {
            do {
                try await begin(session, request)
            } catch {
                close(session, 1, error.localizedDescription)
                return
            }
            while !session.hasEnded {
                for source in session.sources { await poll(source) }
                endIfDone(session)
                guard !session.hasEnded, (try? await time.sleep(.seconds(15))) != nil else { return }
            }
        }
        return session
    }

    /// Takes no new jobs, and ends the session once the running ones are over.
    func finish(_ session: RunnerSession) {
        guard !session.isFinishing, !session.hasEnded else { return }
        session.isFinishing = true
        let running = copies(of: session).filter { $0.stage == .running }
        if !running.isEmpty { session.report("Taking no new jobs. \(running.count == 1 ? "One is" : "\(running.count) are") still running") }
        for copy in copies(of: session) where copy.stage == .preparing { copy.end(.unneeded) }
        for source in session.sources { Task { await poll(source) } }
        endIfDone(session)
    }

    /// Ends the session with everything it runs, because nobody is there any more to see it.
    func hangUp(_ session: RunnerSession) {
        for copy in copies(of: session) { copy.end(.calledOff("nobody is there for it any more")) }
        close(session, 1, "Stopped")
    }

    /// Ends every copy, whatever it is doing, and returns once they are deleted.
    func endCopies(because reason: String) async {
        let ending = copies
        for copy in ending { copy.end(.calledOff(reason)) }
        for copy in ending { await copy.waitUntilDeleted() }
    }

    /// Ends everything, because the daemon does. No machine may start any more when this is called.
    func shutDown() async {
        await endCopies(because: "SwiftVM quits")
        for session in sessions { close(session, 1, "SwiftVM quit") }
    }

    private func copies(of session: RunnerSession) -> [RunnerCopy] {
        copies.filter { $0.source.session === session }
    }

    /// Checks everything that can be checked before the first job, so that what is wrong is said now.
    private func begin(_ session: RunnerSession, _ request: RunnerRequest) async throws {
        guard let token = request.token, !token.isEmpty else { throw RunnerProblem("Sign in to GitHub first: `gh auth login`, or set GH_TOKEN") }
        guard !request.repositories.isEmpty else { throw RunnerProblem("Name a repository to serve, as owner/name") }
        for settings in request.repositories {
            guard RunnerRepository.isValidName(settings.name) else { throw RunnerProblem("A repository is named as owner/name") }
            let families = GuestFamily.allCases.filter { settings.templates[$0.rawValue] != nil }
            guard !families.isEmpty else { throw RunnerProblem("Name a template for “\(settings.name)”, with --linux, --macos or --windows") }
            for (family, template) in families.compactMap({ family in settings.templates[family.rawValue].map { (family, $0) } }) {
                _ = try machines.checkRunnerTemplate(template, for: family)
                try await machines.checkRunnerDisk(of: template)
            }
            let served = sessions.flatMap(\.sources).map { $0.settings.name.lowercased() }
            guard !served.contains(settings.name.lowercased()) else { throw RunnerProblem("“\(settings.name)” is served already") }
            session.sources.append(RunnerSource(settings: settings, github: connect(settings.name, token), session: session))
        }
        for source in session.sources {
            // One question for each permission the token needs.
            _ = try await source.github.visibility()
            _ = try await source.github.openJobs()
            do {
                _ = try await source.github.package(for: .linux)
            } catch RunnerGitHubError.noPackage {
                // The question was answered. A job waits for the package when there is one.
            }
            let labels = GuestFamily.allCases.filter { source.settings.templates[$0.rawValue] != nil }.map { RunnerSource.labels(for: $0)[0] }
            session.report("Serving \(source.settings.name): \(labels.joined(separator: ", "))")
        }
    }

    private func endIfDone(_ session: RunnerSession) {
        guard session.isFinishing, copies(of: session).isEmpty else { return }
        if session.isSignedOut {
            close(session, 1, RunnerGitHubError.signInRefused.localizedDescription)
        } else {
            close(session, 0, "Stopped")
        }
    }

    private func close(_ session: RunnerSession, _ status: Int32, _ message: String) {
        session.end(status, message)
        session.isFinishing = true
        sessions.removeAll { $0 === session }
    }

    // MARK: Polling

    private func poll(_ source: RunnerSource) async {
        let freeDisk = await machines.freeRunnerDisk()
        if let freeDisk, freeDisk < Self.diskToGoOn {
            for copy in copies { copy.end(.calledOff("less than 5 GB is free on this Mac's disk")) }
        }
        let session = source.session
        guard !source.isPolling, !session.isSignedOut, !session.hasEnded, source.nextPoll.map({ $0 <= time.now() }) ?? true else { return }
        source.isPolling = true
        defer { source.isPolling = false }
        do {
            let open = try await source.github.openJobs()
            try await source.take(open, visibility: source.github.visibility())
            for copy in copies where copy.source === source {
                var job = open.first { $0.job.runnerName == copy.name }?.job
                // A run that is over isn't among the open ones.
                if job == nil, let run = copy.runID { job = try await source.github.jobs(ofRun: run).first { $0.runnerName == copy.name } }
                await copy.look(at: job, hasWork: source.queue.contains { $0.family == copy.family }, isFinishing: session.isFinishing)
            }
            source.recovered()
        } catch RunnerGitHubError.signInRefused {
            signOut(session)
        } catch let error as RunnerGitHubError {
            source.failed(error, now: time.now())
        } catch {
            return
        }
        startCopies(freeDisk: freeDisk)
    }

    /// Lets the jobs that run come to their end. No question can be asked about them any more.
    private func signOut(_ session: RunnerSession) {
        guard !session.isSignedOut else { return }
        session.isSignedOut = true
        session.isFinishing = true
        session.report("GitHub no longer takes the sign-in. Jobs that are running finish, and no new ones start", isProblem: true)
        for copy in copies(of: session) where copy.stage != .running { copy.end(.unneeded) }
        endIfDone(session)
    }

    // MARK: Starting

    /// Starts a copy for the oldest job of each system that has none running.
    private func startCopies(freeDisk: UInt64?) {
        for family in GuestFamily.allCases where !copies.contains(where: { $0.family == family }) {
            let waiting = sessions.filter { !$0.isFinishing }.flatMap(\.sources).compactMap { source in
                source.queue.first { $0.family == family }.map { (source: source, job: $0.job) }
            }
            guard let next = waiting.min(by: { $0.job.id < $1.job.id }) else { continue }
            if let pause = pausedUntil[family], time.now() < pause { continue }
            if let reason = reasonToWait(next.source.settings.templates[family.rawValue] ?? "", family, freeDisk: freeDisk) {
                let message = "\(next.job.shownName): waits, because \(reason)"
                if next.source.saidToWait != message { next.source.report(message) }
                next.source.saidToWait = message
                continue
            }
            next.source.saidToWait = nil
            next.source.queue.removeAll { $0.job.id == next.job.id }
            let copy = RunnerCopy(for: next.job, family: family, source: next.source, machines: machines, time: time)
            copies.append(copy)
            copy.start { [weak self] in self?.copyEnded($0, $1) }
        }
    }

    /// What a new copy has to wait for: the person's machines come first.
    private func reasonToWait(_ template: String, _ family: GuestFamily, freeDisk: UInt64?) -> String? {
        let resources = machines.runnerResources
        guard resources.allowsStarting else { return "SwiftVM quits" }
        let memory: UInt64
        do {
            memory = try machines.checkRunnerTemplate(template, for: family)
        } catch {
            return error.localizedDescription
        }
        if let freeDisk, freeDisk < Self.diskToStart { return "less than 30 GB is free on this Mac's disk" }
        // Copies that are still being made don't show among the machines that are up.
        let coming = copies.filter { !$0.hasStarted }
        if family == .macOS, resources.macOSGuests + coming.filter({ $0.family == .macOS }).count >= Self.macOSGuestLimit {
            return "two macOS guests are running, and macOS runs no more at once"
        }
        let promised = coming.reduce(UInt64(0)) { sum, copy in
            sum + ((try? machines.checkRunnerTemplate(copy.source.settings.templates[copy.family.rawValue] ?? "", for: copy.family)) ?? 0)
        }
        return memory + promised > resources.freeMemory ? "the machines that are running leave too little memory" : nil
    }

    private func copyEnded(_ copy: RunnerCopy, _ ending: RunnerCopy.Ending) {
        copies.removeAll { $0 === copy }
        let source = copy.source
        switch ending {
        case .failed:
            source.tries[copy.wanted.id, default: 0] += 1
            if source.tries[copy.wanted.id] == Self.triesForAJob {
                source.report("\(copy.wanted.shownName): left alone after \(Self.triesForAJob) copies came to nothing", isProblem: true)
            }
        case .mustWait:
            pausedUntil[copy.family] = time.now() + .seconds(60)
        case .finished, .unneeded, .refused, .calledOff:
            break
        }
        endIfDone(source.session)
        // The next job needn't wait for the next look.
        Task { await poll(source) }
    }

    /// A Mac that goes to sleep ends its jobs. It may sleep while there are none.
    private func keepAwake() {
        if copies.isEmpty, let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        } else if !copies.isEmpty, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: "A GitHub job is running")
        }
    }
}
