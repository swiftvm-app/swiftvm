import Foundation
import Installers
import SwiftVMProtocol
import Synchronization
@testable import VMDaemon

/// GitHub's side of the runners, as far as they ask for it: a repository with its runs, jobs and runners.
final class FakeGitHub: Sendable {
    static let token = "gho_doNotShowThis"
    static let repositoryID = 1

    struct Run {
        var id: Int
        var event = "push"
        var path = ".github/workflows/ci.yml"
        /// The repository its commit is from. `nil` for a fork that was deleted.
        var head: Int? = FakeGitHub.repositoryID
    }

    struct Job {
        var id: Int
        var run: Int
        var name = "build"
        var status = "queued"
        var labels = ["swiftvm-linux"]
        var runner: String?
    }

    typealias Failure = @Sendable () throws -> (status: Int, headers: [String: String], body: String)?

    struct State {
        var visibility = "private"
        var runs: [Run] = []
        var jobs: [Job] = []
        /// The runners GitHub knows, by their names.
        var runners: [String: Int] = [:]
        /// Everything that was ever registered, in order.
        var registered: [String] = []
        /// Answers with this instead, whatever is asked, unless it returns `nil`.
        var failure: Failure?
        /// Whether the token may only look at runners.
        var refusesToRegister = false
        var requests: [URLRequest] = []
        var answeredNotModified = 0
        /// Says that a runner is running a job, before the jobs show it.
        var isBusy = false
        /// Whether GitHub lists its runners with their checksums.
        var listsChecksums = true
    }

    let state = Mutex(State())

    func change<Result>(_ change: (inout sending State) -> sending Result) -> sending Result {
        state.withLock(change)
    }

    func client(_ repository: String = "owner/repo", now: @escaping @Sendable () -> Date = { Date() }) -> RunnerGitHub {
        RunnerGitHub(repository: repository, token: Self.token, send: { try self.answer($0) }, now: now)
    }

    func answer(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        try state.withLock { state in
            state.requests.append(request)
            if let (status, headers, body) = try state.failure?() {
                return Self.response(to: request, status, headers, Data(body.utf8))
            }
            let (status, value) = Self.route(request, &state)
            let body = try value.map { try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .fragmentsAllowed]) } ?? Data()
            guard request.httpMethod == "GET", status == 200 else { return Self.response(to: request, status, [:], body) }
            let tag = "W/\"\(body.base64EncodedString().hashValue)\""
            if request.value(forHTTPHeaderField: "If-None-Match") == tag {
                state.answeredNotModified += 1
                return Self.response(to: request, 304, ["ETag": tag], Data())
            }
            return Self.response(to: request, 200, ["ETag": tag], body)
        }
    }

    private static func response(to request: URLRequest, _ status: Int, _ headers: [String: String], _ body: Data) -> (Data, HTTPURLResponse) {
        (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!)
    }

    private static func route(_ request: URLRequest, _ state: inout State) -> (status: Int, body: Any?) {
        let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        // Past `/repos/owner/repo`.
        let path = components.path.split(separator: "/").dropFirst(3).map(String.init)
        func json(_ run: Run) -> [String: Any] {
            [
                "id": run.id, "event": run.event, "path": run.path, "repository": ["id": repositoryID],
                "head_repository": run.head.map { ["id": $0] as Any } ?? NSNull(),
            ]
        }
        func json(_ job: Job) -> [String: Any] {
            [
                "id": job.id, "run_id": job.run, "name": job.name, "status": job.status, "labels": job.labels,
                "runner_name": job.runner as Any? ?? NSNull(),
            ]
        }
        switch (request.httpMethod ?? "GET", path.first, path.count) {
        case ("GET", nil, _):
            return (200, ["visibility": state.visibility, "private": state.visibility != "public"])
        case ("GET", _, 2):
            // A run is queued or under way as long as one of its jobs is, and is in one list only.
            let runs = state.runs.filter { run in
                let states = Set(state.jobs.filter { $0.run == run.id }.map(\.status))
                let status = states.contains("in_progress") ? "in_progress" : states.contains("queued") ? "queued" : "completed"
                return status == query["status"]
            }
            let (page, count) = (Int(query["page"] ?? "1")!, Int(query["per_page"]!)!)
            return (200, ["total_count": runs.count, "workflow_runs": runs.dropFirst((page - 1) * count).prefix(count).map(json)])
        case ("GET", _, 3) where path[1] == "runs":
            guard let run = state.runs.first(where: { String($0.id) == path[2] }) else { return (404, nil) }
            return (200, json(run))
        case ("GET", _, 4):
            guard state.runs.contains(where: { String($0.id) == path[2] }) else { return (404, nil) }
            let jobs = state.jobs.filter { String($0.run) == path[2] }
            let (page, count) = (Int(query["page"]!)!, Int(query["per_page"]!)!)
            return (200, ["total_count": jobs.count, "jobs": jobs.dropFirst((page - 1) * count).prefix(count).map(json)])
        case ("GET", _, 3):
            let offered = ["linux", "osx", "win"].flatMap { system in
                ["x64", "arm64"].map { architecture in
                    [
                        "os": system, "architecture": architecture,
                        "sha256_checksum": state.listsChecksums ? "\(system)-\(architecture)" : "",
                        "download_url": "https://github.com/actions/runner/\(system)-\(architecture).tar.gz",
                    ]
                }
            }
            return (200, offered)
        case ("POST", _, _) where state.refusesToRegister:
            return (403, ["message": "Resource not accessible by personal access token"])
        case ("POST", _, _):
            let asked = try! JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            let name = asked["name"] as! String
            state.registered.append(name)
            state.runners[name] = state.registered.count
            return (201, ["runner": ["id": state.registered.count], "encoded_jit_config": "configuration-of-\(name)"])
        default:
            guard let runner = state.runners.first(where: { String($0.value) == path.last }) else { return (404, nil) }
            if state.isBusy || state.jobs.contains(where: { $0.runner == runner.key && $0.status == "in_progress" }) {
                return (422, ["message": "Runner is currently running a job"])
            }
            state.runners[runner.key] = nil
            return (204, nil)
        }
    }
}

extension RunnerTime {
    /// Time that is there as soon as someone waits for it, so that two minutes take none.
    static func impatient() -> RunnerTime {
        let time = Mutex(ContinuousClock.now)
        return RunnerTime(now: { time.withLock { $0 } }, sleep: { duration in
            try Task.checkCancellation()
            time.withLock { $0 += duration }
            await Task.yield()
        })
    }
}

/// The machines' side of the runners: copies that are ready at once and do as a test says.
@MainActor
final class FakeRunnerMachines: RunnerMachines {
    final class Answers: Sendable {
        private let lines = Mutex<[String]>([])
        var all: [String] { lines.withLock { $0 } }
        func add(_ line: String) { lines.withLock { $0.append(line) } }
    }

    /// A copy, and the ends of what runs in it that belong to the guest.
    final class Copy {
        let name: String
        var clock: TimeInterval = 0
        let hold = AsyncStream<String>.makeStream()
        let runner = AsyncStream<String>.makeStream()
        /// What was written to the hold script.
        let answers = Answers()
        var configuration: String?
        var isDeleted = false

        init(name: String) { self.name = name }

        /// The hook in the guest asks for the job of `run`.
        func ask(_ run: Int) { hold.continuation.yield("run \(run)") }
        /// The runner ends, as it does after its job.
        func endRunner() { runner.continuation.finish() }
    }

    var freeDisk: UInt64? = 500_000_000_000
    var resources = RunnerResources(freeMemory: 64 << 30, macOSGuests: 0)
    var templates: [String: UInt64] = ["CI Linux": 8 << 30, "CI macOS": 8 << 30, "CI Windows": 8 << 30]
    private(set) var copies: [UUID: Copy] = [:]
    /// Every copy there was, in order.
    private(set) var made: [Copy] = []
    /// How far each guest's clock is off, and whether it can be set.
    var clockOffset: TimeInterval = 0
    var canSetClock = true
    /// Keeps a copy from starting, with this.
    var startProblem: (any Error)?
    /// Runs before a copy is told to be ready.
    var duringStart: (() async -> Void)?

    var current: Copy? { made.last.flatMap { $0.isDeleted ? nil : $0 } }

    var runnerResources: RunnerResources { resources }
    func freeRunnerDisk() async -> UInt64? { freeDisk }
    func checkRunnerDisk(of template: String) async throws {}

    func checkRunnerTemplate(_ template: String, for family: GuestFamily) throws -> UInt64 {
        guard let memory = templates[template] else { throw RunnerProblem("No template named “\(template)”") }
        return memory
    }

    func fetchRunner(_ package: RemoteImage) async throws -> URL { URL(fileURLWithPath: "/dev/null") }

    func makeRunnerCopy(of template: String, named name: String) async throws -> UUID {
        let (id, copy) = (UUID(), Copy(name: name))
        copy.clock = clockOffset
        copies[id] = copy
        made.append(copy)
        return id
    }

    func startRunnerCopy(_ id: UUID) async throws {
        await duringStart?()
        try Task.checkCancellation()
        if let startProblem { throw startProblem }
    }

    func runnerClock(in id: UUID) async throws -> Date { Date().addingTimeInterval(copies[id]!.clock) }
    func setRunnerClock(in id: UUID) async { if canSetClock { copies[id]?.clock = 0 } }
    func installRunner(_ package: URL, in id: UUID) async throws {}

    func openRunnerHold(in id: UUID) async throws -> RunnerCommand {
        let copy = copies[id]!
        copy.hold.continuation.yield("ready")
        return RunnerCommand(lines: copy.hold.stream, send: { [answers = copy.answers] in answers.add($0) })
    }

    func openRunner(in id: UUID, configuration: String) async throws -> RunnerCommand {
        copies[id]!.configuration = configuration
        return RunnerCommand(lines: copies[id]!.runner.stream, send: { _ in })
    }

    func deleteRunnerCopy(_ id: UUID) async throws {
        guard let copy = copies.removeValue(forKey: id) else { return }
        copy.isDeleted = true
        copy.hold.continuation.finish()
        copy.runner.continuation.finish()
    }
}

/// A keychain of nobody's.
final class FakeKeychain: Sendable {
    let tokens = Mutex<[String: String]>([:])
    /// Is thrown at whoever asks.
    let problem = Mutex<RunnerProblem?>(nil)

    var keychain: RunnerKeychain {
        RunnerKeychain(
            read: { repository in
                if let problem = self.problem.withLock({ $0 }) { throw problem }
                return self.tokens.withLock { $0[repository.lowercased()] }
            },
            save: { token, repository in
                if let problem = self.problem.withLock({ $0 }) { throw problem }
                self.tokens.withLock { $0[repository.lowercased()] = token }
            }
        )
    }
}

/// Time that stands still until a test moves it on.
final class ManualTime: Sendable {
    private struct State {
        var now = ContinuousClock.now
        var sleepers: [UUID: (duration: Duration, until: ContinuousClock.Instant, wake: CheckedContinuation<Void, any Error>)] = [:]
    }

    private let state = Mutex(State())

    var time: RunnerTime {
        RunnerTime(now: { self.state.withLock { $0.now } }, sleep: { try await self.sleep($0) })
    }

    private func sleep(_ duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let isCancelled = state.withLock { state in
                    guard !Task.isCancelled else { return true }
                    state.sleepers[id] = (duration, state.now + duration, continuation)
                    return false
                }
                if isCancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            state.withLock { $0.sleepers.removeValue(forKey: id) }?.wake.resume(throwing: CancellationError())
        }
    }

    /// Whether someone waits for this much time to pass.
    func isAwaited(_ duration: Duration) -> Bool {
        state.withLock { $0.sleepers.values.contains { $0.duration == duration } }
    }

    func advance(_ duration: Duration) {
        let due = state.withLock { state in
            state.now += duration
            let due = state.sleepers.filter { $0.value.until <= state.now }
            for id in due.keys { state.sleepers[id] = nil }
            return due.values.map(\.wake)
        }
        for sleeper in due { sleeper.resume() }
    }
}
