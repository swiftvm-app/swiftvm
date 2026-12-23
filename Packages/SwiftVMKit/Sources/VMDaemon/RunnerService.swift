import Foundation
import Observation
import SwiftVMProtocol
import VMControl

/// A repository that is being served, and what is known of its jobs.
@MainActor @Observable
final class RunnerSource {
    struct QueuedJob: Equatable {
        var family: GuestFamily
        var job: RunnerJob
    }

    /// They can change while the repository is served, and then go for the jobs that are asked about next.
    var settings: RunnerRepository
    var github: RunnerGitHub
    let session: RunnerSession

    /// The jobs that wait for a copy, oldest first.
    var queue: [QueuedJob] = []
    /// How many copies came to nothing for a job.
    @ObservationIgnored var tries: [Int: Int] = [:]
    /// The jobs that were named because a setting holds them back.
    @ObservationIgnored private var named: Set<Int> = []
    /// Why the next job of each system waits, as it was last said.
    var saidToWait: [GuestFamily: String] = [:]
    private(set) var heldBack: RunnerSnapshot.HeldBack?

    @ObservationIgnored var isPolling = false
    /// GitHub isn't asked before this.
    @ObservationIgnored var nextPoll: ContinuousClock.Instant?
    @ObservationIgnored private var pause = Duration.seconds(15)
    private var problem: RunnerGitHubError?
    /// How often GitHub refused the token since it last answered.
    @ObservationIgnored var refusals = 0
    /// What last went wrong with a copy, until a job goes well.
    var trouble: String?

    init(settings: RunnerRepository, github: RunnerGitHub, session: RunnerSession) {
        self.settings = settings
        self.github = github
        self.session = session
    }

    /// Says what became of a job or a copy.
    func report(_ message: String, isProblem: Bool = false) {
        if isProblem { trouble = message }
        say(message, isProblem: isProblem)
    }

    private func say(_ message: String, isProblem: Bool = false) {
        session.report((session.sources.count > 1 ? "\(settings.name) " : "") + message, isProblem: isProblem)
    }

    func holdBack(_ job: String, because refusal: RunnerRefusal) {
        heldBack = .init(job: job, reason: refusal.reason, option: refusal.option)
    }

    /// Goes on with other settings, and another token if there is one. Everything that was said and tried
    /// under the old ones starts over.
    func change(to settings: RunnerRepository, github: RunnerGitHub?) {
        self.settings = settings
        (queue, tries, named, saidToWait, heldBack, trouble) = ([], [:], [], [:], nil, nil)
        guard let github else { return }
        self.github = github
        (problem, nextPoll, pause, refusals) = (nil, nil, .seconds(15), 0)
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

    func take(_ open: [(run: RunnerRun, job: RunnerJob)], visibility: RunnerVisibility) {
        let known = Set(open.map(\.job.id))
        named.formIntersection(known)
        tries = tries.filter { known.contains($0.key) }
        var queue: [QueuedJob] = []
        for (run, job) in open where job.status == "queued" {
            guard let family = family(for: job.labels) else { continue }
            if let refusal = settings.refusal(of: run, visibility: visibility) {
                guard named.insert(job.id).inserted else { continue }
                report("\(job.shownName): not run, because \(refusal.explanation)")
                holdBack(job.shownName, because: refusal)
            } else if tries[job.id, default: 0] < RunnerService.triesForAJob {
                queue.append(QueuedJob(family: family, job: job))
            }
        }
        // GitHub numbers jobs as they come.
        self.queue = queue.sorted { $0.job.id < $1.job.id }
    }

    /// Asks GitHub anew whether a job waits that a copy of `family` may run.
    func hasJob(for family: GuestFamily) async throws -> Bool {
        let open = try await github.openJobs()
        try await take(open, visibility: github.visibility())
        return queue.contains { $0.family == family }
    }

    // MARK: Trouble

    func recovered() {
        (nextPoll, pause, refusals) = (nil, .seconds(15), 0)
        guard problem != nil else { return }
        problem = nil
        say("GitHub answers again")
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
        if isNews { say(error.localizedDescription, isProblem: true) }
    }

    /// What is wrong between SwiftVM and GitHub.
    var problems: [String] {
        var asking = session.isSignedOut ? nil : problem?.localizedDescription
        if asking != nil, session.isAdded, problem == .signInRefused {
            asking = "GitHub refused the token. SwiftVM asks again within five minutes, and takes no new jobs until then"
        }
        return [session.signInProblem, asking, trouble].compactMap { $0 }
    }
}

/// What one `swiftvm runner serve` asked for, for as long as it is connected. Or a repository that was
/// added, for as long as it is.
@MainActor @Observable
final class RunnerSession {
    /// Whether it is about a repository that was added. Nobody reads its events then. What they would
    /// want to know is in ``RunnerService/snapshot``.
    let isAdded: Bool
    var sources: [RunnerSource] = []
    private let send: (RunnerEvent) -> Void
    /// No new jobs are taken.
    var isFinishing = false
    /// There is no token, or none that GitHub takes, so there is nothing to ask it.
    var isSignedOut = false
    /// Why that is, for a repository that was added.
    var signInProblem: String?
    var hasEnded = false
    @ObservationIgnored var loop: Task<Void, Never>?

    init(isAdded: Bool, send: @escaping (RunnerEvent) -> Void) {
        self.isAdded = isAdded
        self.send = send
    }

    var takesJobs: Bool { !isFinishing && !isSignedOut }

    func report(_ message: String, isProblem: Bool = false) {
        guard !hasEnded else { return }
        send(RunnerEvent(message: message, isProblem: isProblem ? true : nil))
    }

    func end(_ status: Int32, _ message: String) {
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
@MainActor @Observable
final class RunnerService {
    /// How many copies may come to nothing before a job is left alone.
    static let triesForAJob = 3
    /// How often in a row GitHub has to refuse the token of a repository that was added, five minutes
    /// apart, before it isn't asked any more. GitHub has refused good ones while it had trouble, and
    /// there may be nobody to sign in again.
    static let refusalsToSignOut = 3
    private static let gigabyte: UInt64 = 1_000_000_000
    /// A job fills its copy's disk, and the copy is on the same disk as the person's machines.
    private static let diskToStart = 30 * gigabyte
    private static let diskToGoOn = 5 * gigabyte
    /// macOS runs no more macOS guests than this at once.
    private static let macOSGuestLimit = 2

    @ObservationIgnored unowned let machines: any RunnerMachines
    private let time: RunnerTime
    let connect: (_ repository: String, _ token: String) -> RunnerGitHub
    /// Has the list of the repositories that were added.
    let directory: URL
    let keychain: RunnerKeychain
    /// Called when a repository was added or removed, to have the daemon start at login or not.
    @ObservationIgnored var onAddedChange: (() throws -> Void)?
    var added = RunnerSettings()
    /// Why the list couldn't be read. It stays as it is until the next repository is added.
    var listProblem: String?
    /// The repositories that are being added or removed, in lower case.
    @ObservationIgnored var changing: Set<String> = []
    var sessions: [RunnerSession] = []
    private(set) var copies: [RunnerCopy] = [] {
        didSet { keepAwake() }
    }
    /// macOS wouldn't start a copy of this system. It isn't asked again before this.
    @ObservationIgnored private var pausedUntil: [GuestFamily: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var activity: (any NSObjectProtocol)?

    init(
        machines: any RunnerMachines, directory: URL, keychain: RunnerKeychain = .login(), time: RunnerTime = RunnerTime(),
        connect: @escaping (_ repository: String, _ token: String) -> RunnerGitHub = {
            RunnerGitHub(repository: $0, token: $1, send: RunnerGitHubSession.send)
        }
    ) {
        self.machines = machines
        self.directory = directory
        self.keychain = keychain
        self.time = time
        self.connect = connect
    }

    /// Whether there is a repository to ask about. One that was added counts even while GitHub doesn't
    /// take its token.
    var isServing: Bool { !sessions.isEmpty || !copies.isEmpty }

    /// Why the daemon can't quit just now, for the command line. Repositories that were added are served
    /// again when it next starts, so only a job of theirs keeps it.
    var reasonNotToQuit: String? {
        if sessions.contains(where: { !$0.isAdded }) { return "Stop `swiftvm runner serve` first." }
        return copies.first.map { "“\($0.name)” is running a GitHub job. Try again once it is over, or stop that machine to end it." }
    }

    // MARK: Sessions

    /// Serves the repositories until the session is finished or hung up on. What happens goes to
    /// `report`, whose last event says how it ended.
    func serve(_ request: RunnerRequest, report: @escaping (RunnerEvent) -> Void) -> RunnerSession {
        let session = RunnerSession(isAdded: false, send: report)
        sessions.append(session)
        session.loop = Task {
            do {
                try await begin(session, request)
            } catch {
                close(session, 1, error.localizedDescription)
                return
            }
            await run(session)
        }
        return session
    }

    func run(_ session: RunnerSession) async {
        // Without a token there is nothing to do but to look after the copies that still run.
        while !session.hasEnded, !session.isSignedOut || !copies(of: session).isEmpty {
            for source in session.sources { await poll(source) }
            endIfDone(session)
            guard !session.hasEnded, (try? await time.sleep(.seconds(15))) != nil else { return }
        }
    }

    /// Takes no new jobs, and ends the session once the running ones are over.
    func finish(_ session: RunnerSession) {
        guard !session.isFinishing, !session.hasEnded else { return }
        session.isFinishing = true
        let running = copies(of: session).filter { $0.stage == .running }
        if !running.isEmpty { session.report("Taking no new jobs. \(running.count == 1 ? "One is" : "\(running.count) are") still running") }
        for copy in copies(of: session) {
            switch copy.stage {
            case .preparing: copy.end(.unneeded)
            // GitHub could still give it a job, and the next look may be minutes away.
            case .registered: Task { await copy.endUnlessBusy() }
            case .running: break
            }
        }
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

    func copies(of session: RunnerSession) -> [RunnerCopy] {
        copies.filter { $0.source.session === session }
    }

    /// Checks everything that can be checked before the first job, so that what is wrong is said now.
    private func begin(_ session: RunnerSession, _ request: RunnerRequest) async throws {
        guard let token = request.token, !token.isEmpty else { throw RunnerProblem("Sign in to GitHub first: `gh auth login`, or set GH_TOKEN") }
        guard !request.repositories.isEmpty else { throw RunnerProblem("Name a repository to serve, as owner/name") }
        for settings in request.repositories {
            let settings = try await checked(settings)
            guard !changing.contains(settings.name.lowercased()) else { throw RunnerProblem("“\(settings.name)” is just being added or removed") }
            if let other = self.session(serving: settings.name) {
                guard other.isAdded else { throw RunnerProblem("“\(settings.name)” is served already") }
                throw RunnerProblem(other.isFinishing
                    ? "“\(settings.name)” was removed, but a job of it is still running"
                    : "“\(settings.name)” is served in the background already. To serve it here, run `swiftvm runner remove \(settings.name)` first")
            }
            session.sources.append(RunnerSource(settings: settings, github: connect(settings.name, token), session: session))
        }
        for source in session.sources {
            try await Self.checkAccess(source.github)
            session.report("Serving \(source.settings.name): \(source.settings.labels.joined(separator: ", "))")
        }
    }

    /// The settings with the templates they go without, if this Mac can run jobs with them.
    func checked(_ settings: RunnerRepository) async throws -> RunnerRepository {
        guard RunnerRepository.isValidName(settings.name) else { throw RunnerProblem("A repository is named as owner/name") }
        let settings = withTemplates(settings)
        guard !settings.templates.isEmpty else { throw RunnerProblem(Self.noTemplate(for: settings.name)) }
        for (family, template) in settings.templatesByFamily {
            _ = try machines.checkRunnerTemplate(template, for: family)
            try await machines.checkRunnerDisk(of: template)
        }
        return settings
    }

    /// Whoever names no template means those called `runner-linux` and so on, as far as they are there.
    func withTemplates(_ settings: RunnerRepository) -> RunnerRepository {
        var settings = settings
        guard settings.templates.isEmpty else { return settings }
        for family in GuestFamily.allCases {
            let name = "runner-\(RunnerSource.word(for: family))"
            if (try? machines.checkRunnerTemplate(name, for: family)) != nil { settings.templates[family.rawValue] = name }
        }
        return settings
    }

    static func noTemplate(for repository: String) -> String {
        "Name a template for “\(repository)”, with --linux, --macos or --windows. There is no runner-linux, runner-macos or runner-windows to fall back on"
    }

    /// Asks GitHub one question for each permission the token needs.
    static func checkAccess(_ github: RunnerGitHub) async throws {
        _ = try await github.visibility()
        _ = try await github.openJobs()
        do {
            _ = try await github.package(for: .linux)
        } catch RunnerGitHubError.noPackage {
            // The question was answered. A job waits for the package when there is one.
        }
    }

    func session(serving name: String) -> RunnerSession? {
        sessions.first { $0.sources.contains { $0.settings.isNamed(name) } }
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

    func poll(_ source: RunnerSource) async {
        let freeDisk = await machines.freeRunnerDisk()
        if let freeDisk, freeDisk < Self.diskToGoOn {
            for copy in copies { copy.end(.calledOff("less than 5 GB is free on this Mac's disk")) }
        }
        let session = source.session
        guard !source.isPolling, !session.isSignedOut, !session.hasEnded, source.nextPoll.map({ $0 <= time.now() }) ?? true else { return }
        source.isPolling = true
        defer { source.isPolling = false }
        let github = source.github
        do {
            let open = try await github.openJobs()
            try await source.take(open, visibility: github.visibility())
            for copy in copies where copy.source === source {
                var job = open.first { $0.job.runnerName == copy.name }?.job
                // A run that is over isn't among the open ones.
                if job == nil, let run = copy.runID { job = try await github.jobs(ofRun: run).first { $0.runnerName == copy.name } }
                await copy.look(at: job, hasWork: source.queue.contains { $0.family == copy.family }, isFinishing: session.isFinishing)
            }
            source.recovered()
        } catch RunnerGitHubError.signInRefused {
            // There may be another token by now.
            if github === source.github { signInRefused(of: source) }
        } catch let error as RunnerGitHubError {
            guard github === source.github else { return }
            source.failed(error, now: time.now())
        } catch {
            return
        }
        startCopies(freeDisk: freeDisk)
    }

    private func signInRefused(of source: RunnerSource) {
        let session = source.session
        source.refusals += 1
        guard session.isAdded, source.refusals < Self.refusalsToSignOut else { return signOut(session) }
        source.failed(.signInRefused, now: time.now())
        for copy in copies(of: session) where copy.stage != .running { copy.end(.unneeded) }
    }

    /// Lets the jobs that run come to their end. No question can be asked about them any more.
    private func signOut(_ session: RunnerSession) {
        guard !session.isSignedOut else { return }
        session.isSignedOut = true
        if session.isAdded {
            session.signInProblem = "GitHub no longer takes the token. \(Self.howToSignIn(to: session.sources.first?.settings.name ?? ""))"
        } else {
            session.isFinishing = true
        }
        session.report("GitHub no longer takes the sign-in. Jobs that are running finish, and no new ones start", isProblem: true)
        for source in session.sources { source.queue = [] }
        for copy in copies(of: session) where copy.stage != .running { copy.end(.unneeded) }
        endIfDone(session)
    }

    // MARK: Starting

    /// Starts a copy for each system that has none, for the oldest job that needn't wait. What keeps one
    /// repository's jobs waiting, such as a template that is gone, may not matter to another's.
    private func startCopies(freeDisk: UInt64?) {
        for family in GuestFamily.allCases where !copies.contains(where: { $0.family == family }) {
            let isPaused = pausedUntil[family].map { time.now() < $0 } ?? false
            var waiting = sessions.filter(\.takesJobs).flatMap(\.sources).compactMap { source in
                source.queue.first { $0.family == family }.map { (source: source, job: $0.job) }
            }
            waiting.sort { $0.job.id < $1.job.id }
            var kept: [RunnerSource] = []
            for next in waiting {
                if isPaused {
                    kept.append(next.source)
                } else if let reason = reasonToWait(next.source.settings.templates[family.rawValue] ?? "", family, freeDisk: freeDisk) {
                    kept.append(next.source)
                    let message = "\(next.job.shownName): waits, because \(reason)"
                    guard next.source.saidToWait[family] != message else { continue }
                    next.source.saidToWait[family] = message
                    next.source.report(message)
                } else {
                    next.source.queue.removeAll { $0.job.id == next.job.id }
                    let copy = RunnerCopy(for: next.job, family: family, source: next.source, machines: machines, time: time)
                    copies.append(copy)
                    copy.start { [weak self] in self?.copyEnded($0, $1) }
                    break
                }
            }
            for source in sessions.flatMap(\.sources) where source.saidToWait[family] != nil && !kept.contains(where: { $0 === source }) {
                source.saidToWait[family] = nil
            }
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
        case .finished:
            source.trouble = nil
        case .unneeded, .refused, .calledOff:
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

extension RunnerRepository {
    var templatesByFamily: [(family: GuestFamily, template: String)] {
        GuestFamily.allCases.compactMap { family in templates[family.rawValue].map { (family, $0) } }
    }
}
