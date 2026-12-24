import Foundation
import SwiftVMProtocol
import Testing
@testable import VMDaemon

@Suite struct RunnerGitHubTests {
    let github = FakeGitHub()

    @Test func askingAgainCostsNothingWhileNothingChanges() async throws {
        github.change { state in
            state.runs = [.init(id: 7), .init(id: 8)]
            state.jobs = [.init(id: 70, run: 7), .init(id: 80, run: 8, status: "in_progress", runner: "other")]
        }
        let client = github.client()
        let first = try await client.openJobs()
        #expect(first.map(\.job.id) == [70, 80])
        let asked = github.change { $0.requests.count }

        let second = try await client.openJobs()
        #expect(second.map(\.job) == first.map(\.job))
        #expect(second.map(\.run) == first.map(\.run))
        let (all, unchanged) = github.change { ($0.requests, $0.answeredNotModified) }
        #expect(all.count == asked * 2)
        #expect(all.dropFirst(asked).allSatisfy { $0.value(forHTTPHeaderField: "If-None-Match") != nil })
        #expect(unchanged == asked)

        github.change { $0.jobs[0].status = "completed" }
        #expect(try await client.openJobs().map(\.job.id) == [80])
    }

    @Test func aRunWithManyJobsIsReadToItsEnd() async throws {
        github.change { state in
            state.runs = [.init(id: 7)]
            state.jobs = (1...230).map { .init(id: $0, run: 7) }
        }
        #expect(try await github.client().jobs(ofRun: 7).map(\.id) == Array(1...230))
    }

    @Test func aRunBehindHundredsOfOthersIsFound() async throws {
        github.change { state in
            state.runs = (1...230).map { .init(id: $0) }
            state.jobs = [.init(id: 1, run: 230)] + (1...229).map { .init(id: $0 + 1, run: $0) }
        }
        #expect(try await github.client().openJobs().contains { $0.job.id == 1 })
    }

    @Test func aRunThatIsGoneHasNoJobsUnlessTheRepositoryIsGoneToo() async throws {
        let client = github.client()
        #expect(try await client.jobs(ofRun: 7).isEmpty)
        github.change { $0.failure = { (404, [:], "{}") } }
        await #expect(throws: RunnerGitHubError.noAccess(repository: "owner/repo", permission: "read access")) {
            try await client.jobs(ofRun: 7)
        }
    }

    @Test func limitsAreToldFromMissingPermissions() async throws {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let client = github.client(now: { now })
        let cases: [(Int, [String: String], RunnerGitHubError)] = [
            (403, ["Retry-After": "90"], .rateLimited(for: .seconds(90))),
            (429, [:], .rateLimited(for: .seconds(60))),
            (403, ["x-ratelimit-remaining": "0", "x-ratelimit-reset": "1000300"], .rateLimited(for: .seconds(300))),
            (403, ["x-ratelimit-remaining": "12", "x-ratelimit-reset": "1000300"], .noAccess(repository: "owner/repo", permission: "Actions (read)")),
            (404, [:], .noAccess(repository: "owner/repo", permission: "Actions (read)")),
            (401, ["Retry-After": "90"], .signInRefused),
            (502, [:], .unreachable("it answered with status 502")),
        ]
        for (status, headers, expected) in cases {
            github.change { $0.failure = { (status, headers, "{}") } }
            await #expect(throws: expected) { try await client.openJobs() }
        }
    }

    @Test func theTokenIsInTheHeaderAndNowhereElse() async throws {
        let client = github.client()
        github.change { $0.runs = [.init(id: 7)] }
        _ = try await client.openJobs()
        _ = try await client.register(name: "swiftvm-linux-1", labels: ["swiftvm-linux"])
        for request in github.change({ $0.requests }) {
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(FakeGitHub.token)")
            #expect(request.url?.host() == "api.github.com")
            #expect(!request.url!.absoluteString.contains(FakeGitHub.token))
            #expect(!String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains(FakeGitHub.token))
        }
        // Even an answer that repeats it doesn't get it into a message.
        for status in [401, 403, 404, 422, 500] {
            github.change { $0.failure = { (status, [:], #"{"message": "bad \#(FakeGitHub.token)"}"#) } }
            let error = await #expect(throws: RunnerGitHubError.self) { try await client.run(7) }
            let shown = String(describing: error) + (error?.localizedDescription ?? "")
            #expect(!shown.contains(FakeGitHub.token))
        }
    }

    @Test func aRunnerThatIsBusyIsKeptAndOneThatIsGoneIsFine() async throws {
        let client = github.client()
        let runner = try await client.register(name: "swiftvm-linux-1", labels: ["swiftvm-linux"]).runner.id
        github.change { state in
            state.runs = [.init(id: 7)]
            state.jobs = [.init(id: 70, run: 7, status: "in_progress", runner: "swiftvm-linux-1")]
        }
        #expect(try await !client.remove(runner: runner))
        github.change { $0.jobs[0].status = "completed" }
        #expect(try await client.remove(runner: runner))
        #expect(try await client.remove(runner: runner))
    }

    @Test func theRunnerPackageComesWithItsChecksum() async throws {
        let package = try await github.client().package(for: .macOS)
        #expect(package.sha256 == "osx-arm64")
        #expect(package.url.lastPathComponent == "osx-arm64.tar.gz")
        github.change { $0.failure = { (200, [:], #"[{"os":"osx","architecture":"arm64","download_url":"https://example.com/x"}]"#) } }
        await #expect(throws: RunnerGitHubError.self) { try await github.client().package(for: .macOS) }
    }

    @Test func aRequestThatIsCalledOffIsNoOutage() async {
        let github = RunnerGitHub(repository: "owner/repo", token: FakeGitHub.token, send: { _ in throw URLError(.cancelled) })
        await #expect(throws: CancellationError.self) { try await github.visibility() }
        let offline = RunnerGitHub(repository: "owner/repo", token: FakeGitHub.token, send: { _ in throw URLError(.notConnectedToInternet) })
        await #expect(throws: RunnerGitHubError.self) { try await offline.visibility() }
    }
}
