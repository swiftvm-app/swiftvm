import Foundation
import GuestChannel
import Installers
import SwiftVMProtocol

/// What the runners read about a repository.
struct RunnerVisibility: Decodable, Sendable, Equatable {
    /// `public`, `private` or `internal`.
    var visibility: String?

    /// Whether only the people who were let into the repository can see it. GitHub's own `private` is
    /// also true for one that everybody in an enterprise can see.
    var isPrivate: Bool { visibility == "private" }
}

/// One run of a workflow.
struct RunnerRun: Decodable, Sendable, Equatable {
    struct Repository: Decodable, Sendable, Equatable {
        var id: Int
    }

    var id: Int
    var event: String
    /// The workflow file, which may end in `@` and the branch it was read from.
    var path: String?
    var repository: Repository
    /// Where the commit comes from that the run is for: a fork, or the repository itself. Missing once the
    /// fork is deleted.
    var headRepository: Repository?

    enum CodingKeys: String, CodingKey {
        case id, event, path, repository
        case headRepository = "head_repository"
    }
}

/// One job of a run.
struct RunnerJob: Decodable, Sendable, Equatable {
    var id: Int
    var runID: Int
    var name: String
    /// `queued`, `in_progress`, `completed` and others.
    var status: String
    /// What it asks of a runner.
    var labels: [String]
    /// The runner it was given to.
    var runnerName: String?

    enum CodingKeys: String, CodingKey {
        case id, name, status, labels
        case runID = "run_id"
        case runnerName = "runner_name"
    }

    /// Its name, which whoever wrote the workflow chose, fit to show on a line.
    var shownName: String { ShownText.line(name, limit: 80) }
}

/// A runner that GitHub was told of. It takes one job.
struct RunnerRegistration: Decodable, Sendable {
    struct Runner: Decodable, Sendable {
        var id: Int
    }

    var runner: Runner
    /// What the runner needs to say who it is, encoded. Whoever has it can take the job.
    var configuration: String

    enum CodingKeys: String, CodingKey {
        case runner
        case configuration = "encoded_jit_config"
    }
}

enum RunnerGitHubError: Error, LocalizedError, Equatable {
    /// GitHub doesn't take the sign-in any more, or never did.
    case signInRefused
    /// The sign-in is fine but isn't allowed this.
    case noAccess(repository: String, permission: String)
    /// Too many requests. GitHub said how long to wait.
    case rateLimited(for: Duration)
    case unreachable(String)
    /// GitHub's list of runners has none for a system, or none that could be checked after its download.
    /// It has been seen to answer so once, and with the whole list a moment later.
    case noPackage(GuestFamily)
    case refused(status: Int, message: String)

    /// Whether it says something about GitHub or the sign-in, and nothing about what was asked. Asking
    /// again doesn't help a token that is allowed to look at runners and not to register one.
    var isAboutGitHub: Bool {
        switch self {
        case .refused, .noAccess: false
        case .signInRefused, .rateLimited, .unreachable, .noPackage: true
        }
    }

    var errorDescription: String? {
        switch self {
        case .signInRefused:
            "GitHub refused the token. Use one that is still valid. The command line takes it from GH_TOKEN or `gh auth login`"
        case .noAccess(let repository, let permission):
            "GitHub doesn't let this sign-in serve “\(repository)”. The token needs \(permission) on it"
        case .rateLimited(let time):
            "GitHub takes no more requests for the next \(time.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide)))"
        case .unreachable(let reason):
            "GitHub can't be reached: \(reason)"
        case .noPackage(let family):
            "GitHub lists no runner for \(family.displayName) on ARM64 with a checksum at the moment"
        case .refused(let status, let message):
            "GitHub answered with status \(status)\(message.isEmpty ? "" : ": \(message)")"
        }
    }
}

/// The part of GitHub's API that runners need, for one repository.
///
/// The token is in the requests' header and nowhere else. No error from here has it.
actor RunnerGitHub {
    typealias Send = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    nonisolated let repository: String
    private let token: String
    private let send: Send
    private let now: @Sendable () -> Date
    /// The last answer to each question that is asked again and again. GitHub doesn't count a request
    /// that it answers with "not modified".
    private var answers: [URL: (tag: String, body: Data)] = [:]

    init(repository: String, token: String, send: @escaping Send, now: @escaping @Sendable () -> Date = { Date() }) {
        self.repository = repository
        self.token = token
        self.send = send
        self.now = now
    }

    // MARK: Questions

    func visibility() async throws -> RunnerVisibility {
        try await get("", needing: "read access")
    }

    /// The jobs of every run that waits for a runner or is under way, each with its run.
    func openJobs() async throws -> [(run: RunnerRun, job: RunnerJob)] {
        struct Runs: Decodable, Sendable {
            var workflow_runs: [RunnerRun]
        }
        var runs: [Int: RunnerRun] = [:]
        for status in ["queued", "in_progress"] {
            // The newest come first, a hundred at a time, and GitHub lists a thousand at most.
            for page in 1...10 {
                let listed: Runs = try await get("/actions/runs", ["status": status, "per_page": "100", "page": "\(page)"], needing: Self.actions)
                for run in listed.workflow_runs { runs[run.id] = run }
                if listed.workflow_runs.count < 100 { break }
            }
        }
        var found: [(RunnerRun, RunnerJob)] = []
        for run in runs.values.sorted(by: { $0.id < $1.id }) {
            found += try await jobs(ofRun: run.id).map { (run, $0) }
        }
        // Runs that are over aren't asked about again.
        answers = answers.filter { url, _ in
            guard let run = Self.run(in: url) else { return true }
            return runs[run] != nil
        }
        return found
    }

    func run(_ id: Int) async throws -> RunnerRun {
        try await get("/actions/runs/\(id)", needing: Self.actions)
    }

    /// None if there is no such run, which someone may have deleted.
    func jobs(ofRun id: Int) async throws -> [RunnerJob] {
        struct Jobs: Decodable, Sendable {
            var total_count: Int
            var jobs: [RunnerJob]
        }
        var found: [RunnerJob] = []
        // A run has 256 jobs at most for each matrix, and GitHub gives a hundred at a time.
        for page in 1...10 {
            let listed: Jobs = try await get(
                "/actions/runs/\(id)/jobs", ["per_page": "100", "page": "\(page)"], needing: Self.actions, ifMissing: Jobs(total_count: 0, jobs: [])
            )
            found += listed.jobs
            if listed.jobs.isEmpty || found.count >= listed.total_count { break }
        }
        return found
    }

    /// The runner GitHub offers now for `family`, with the checksum that it lists for it.
    func package(for family: GuestFamily) async throws -> RemoteImage {
        struct Package: Decodable, Sendable {
            var os: String
            var architecture: String
            var download_url: URL
            var sha256_checksum: String?
        }
        let system = switch family {
        case .macOS: "osx"
        case .linux: "linux"
        case .windows: "win"
        }
        let offered: [Package] = try await get("/actions/runners/downloads", needing: Self.administration)
        guard let package = offered.first(where: { $0.os == system && $0.architecture == "arm64" }), package.download_url.scheme == "https",
              let checksum = package.sha256_checksum, !checksum.isEmpty
        else { throw RunnerGitHubError.noPackage(family) }
        return RemoteImage(url: package.download_url, sha256: checksum)
    }

    // MARK: Runners

    /// Tells GitHub of a runner for one job. From here on it can be given one.
    func register(name: String, labels: [String]) async throws -> RunnerRegistration {
        struct Runner: Encodable {
            var name: String
            /// The default group, the only one a repository has.
            var runner_group_id = 1
            var labels: [String]
            var work_folder = "_work"
        }
        var request = try request("/actions/runners/generate-jitconfig")
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(Runner(name: name, labels: labels))
        let (body, _) = try await answer(to: request, needing: Self.administration)
        return try decode(body)
    }

    /// Has GitHub forget a runner. Returns `false` if it is running a job, which GitHub doesn't allow.
    /// One that is gone already is fine: GitHub forgets a runner by itself after its job.
    func remove(runner id: Int) async throws -> Bool {
        var request = try request("/actions/runners/\(id)")
        request.httpMethod = "DELETE"
        do {
            _ = try await answer(to: request, needing: Self.administration, acceptsMissing: true)
            return true
        } catch RunnerGitHubError.refused(status: 422, _) {
            return false
        }
    }

    // MARK: Requests

    private static let actions = "Actions (read)"
    private static let administration = "Administration (write)"

    /// The run that `url` asks about, or whose jobs it lists.
    private static func run(in url: URL) -> Int? {
        let parts = url.pathComponents
        guard let runs = parts.lastIndex(of: "runs"), parts.indices.contains(runs + 1) else { return nil }
        return Int(parts[runs + 1])
    }

    private func request(_ path: String, _ query: [String: String] = [:]) throws -> URLRequest {
        var components = URLComponents(string: "https://api.github.com/repos/\(repository)\(path)")
        if !query.isEmpty {
            components?.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard RunnerRepository.isValidName(repository), let url = components?.url else { throw URLError(.badURL) }
        // A question that isn't answered by then is asked again. What waits for it can't wait long.
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        // GitHub turns down requests that don't say what sends them.
        request.setValue("SwiftVM", forHTTPHeaderField: "User-Agent")
        return request
    }

    /// - Parameter ifMissing: What a missing answer means, for something that can be gone while the repository isn't.
    private func get<Value: Decodable>(
        _ path: String, _ query: [String: String] = [:], needing permission: String, ifMissing: Value? = nil
    ) async throws -> Value {
        var request = try request(path, query)
        let url = request.url!
        let known = answers[url]
        if let known { request.setValue(known.tag, forHTTPHeaderField: "If-None-Match") }
        let (body, response) = try await answer(to: request, needing: permission, acceptsMissing: ifMissing != nil)
        if response.statusCode == 404, let ifMissing {
            // GitHub says the same about everything in a repository that the sign-in may no longer see.
            _ = try await visibility()
            return ifMissing
        }
        if response.statusCode == 304, let known { return try decode(known.body) }
        let value: Value = try decode(body)
        answers[url] = response.value(forHTTPHeaderField: "ETag").map { ($0, body) }
        return value
    }

    private func decode<Value: Decodable>(_ body: Data) throws -> Value {
        do {
            return try JSONDecoder().decode(Value.self, from: body)
        } catch {
            throw RunnerGitHubError.refused(status: 200, message: "SwiftVM couldn't read the answer")
        }
    }

    private func answer(to request: URLRequest, needing permission: String, acceptsMissing: Bool = false) async throws -> (Data, HTTPURLResponse) {
        let body: Data
        let response: HTTPURLResponse
        do {
            (body, response) = try await send(request)
        } catch URLError.cancelled {
            // What asked was called off, which says nothing about GitHub.
            throw CancellationError()
        } catch {
            throw RunnerGitHubError.unreachable(error.localizedDescription)
        }
        switch response.statusCode {
        case 200..<300, 304:
            return (body, response)
        case 404 where acceptsMissing:
            return (body, response)
        case 401:
            throw RunnerGitHubError.signInRefused
        case 403, 429:
            // The same status says that there were too many requests and that this one isn't allowed.
            if let wait = limit(in: response) { throw RunnerGitHubError.rateLimited(for: wait) }
            throw RunnerGitHubError.noAccess(repository: repository, permission: permission)
        case 404:
            throw RunnerGitHubError.noAccess(repository: repository, permission: permission)
        case 500...:
            throw RunnerGitHubError.unreachable("it answered with status \(response.statusCode)")
        default:
            struct Problem: Decodable { var message: String? }
            let said = (try? JSONDecoder().decode(Problem.self, from: body))?.message ?? ""
            let shown = ShownText.line(said.replacingOccurrences(of: token, with: "…"), limit: 200)
            throw RunnerGitHubError.refused(status: response.statusCode, message: shown)
        }
    }

    private func limit(in response: HTTPURLResponse) -> Duration? {
        if let seconds = response.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init) {
            return .seconds(max(seconds, 1))
        }
        if response.value(forHTTPHeaderField: "x-ratelimit-remaining") == "0",
           let time = response.value(forHTTPHeaderField: "x-ratelimit-reset").flatMap(Int.init) {
            return .seconds(max(time - Int(now().timeIntervalSince1970), 1))
        }
        // GitHub says to wait a minute when it doesn't say how long.
        return response.statusCode == 429 ? .seconds(60) : nil
    }
}

/// Sends requests to GitHub itself.
final class RunnerGitHubSession: NSObject, URLSessionTaskDelegate {
    static let send: RunnerGitHub.Send = { request in
        let (body, response) = try await session.data(for: request, delegate: RunnerGitHubSession())
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (body, response)
    }

    /// Keeps nothing on disk: no answers, no cookies.
    private static let session = URLSession(configuration: .ephemeral)

    /// A repository that was renamed answers with its new address. The token goes along to that one, and
    /// to no other computer.
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
    ) async -> URLRequest? {
        guard let from = task.originalRequest, request.url?.scheme == "https", request.url?.host() == from.url?.host() else { return nil }
        var next = request
        next.setValue(from.value(forHTTPHeaderField: "Authorization"), forHTTPHeaderField: "Authorization")
        return next
    }
}
