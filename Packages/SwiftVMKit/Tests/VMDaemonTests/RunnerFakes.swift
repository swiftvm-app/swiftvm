import Foundation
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
        var requests: [URLRequest] = []
        var answeredNotModified = 0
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
            return (200, ["total_count": runs.count, "workflow_runs": runs.map(json)])
        case ("GET", _, 3) where path[1] == "runs":
            guard let run = state.runs.first(where: { String($0.id) == path[2] }) else { return (404, nil) }
            return (200, json(run))
        case ("GET", _, 4):
            let jobs = state.jobs.filter { String($0.run) == path[2] }
            let (page, count) = (Int(query["page"]!)!, Int(query["per_page"]!)!)
            return (200, ["total_count": jobs.count, "jobs": jobs.dropFirst((page - 1) * count).prefix(count).map(json)])
        case ("GET", _, 3):
            let offered = ["linux", "osx", "win"].flatMap { system in
                ["x64", "arm64"].map { architecture in
                    [
                        "os": system, "architecture": architecture, "sha256_checksum": "\(system)-\(architecture)",
                        "download_url": "https://github.com/actions/runner/\(system)-\(architecture).tar.gz",
                    ]
                }
            }
            return (200, offered)
        case ("POST", _, _):
            let asked = try! JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            let name = asked["name"] as! String
            state.registered.append(name)
            state.runners[name] = state.registered.count
            return (201, ["runner": ["id": state.registered.count], "encoded_jit_config": "configuration-of-\(name)"])
        default:
            guard let runner = state.runners.first(where: { String($0.value) == path.last }) else { return (404, nil) }
            if state.jobs.contains(where: { $0.runner == runner.key && $0.status == "in_progress" }) {
                return (422, ["message": "Runner is currently running a job"])
            }
            state.runners[runner.key] = nil
            return (204, nil)
        }
    }
}
