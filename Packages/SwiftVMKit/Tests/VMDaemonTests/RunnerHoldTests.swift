import Foundation
import Synchronization
import SwiftVMProtocol
import Testing
@testable import VMDaemon

/// A clock that is there as soon as someone waits for it, so that two minutes take no time.
final class ImpatientClock: Clock {
    private let time = Mutex(ContinuousClock.now)
    var now: ContinuousClock.Instant { time.withLock { $0 } }
    var minimumResolution: Duration { .zero }

    func sleep(until deadline: ContinuousClock.Instant, tolerance: Duration?) async throws {
        try Task.checkCancellation()
        time.withLock { $0 = max($0, deadline) }
        await Task.yield()
    }
}

@Suite struct RunnerRuleTests {
    private static let own = RunnerRun.Repository(id: 1)
    private static let fork = RunnerRun.Repository(id: 2)
    private static let writers = ["push", "pull_request", "workflow_dispatch", "schedule", "release", "repository_dispatch"]
    private static let outsiders = ["pull_request_target", "issue_comment", "issues", "workflow_run", "fork", "watch", ""]

    private func refusal(
        _ event: String, _ head: RunnerRun.Repository?, _ visibility: String?, forks: Bool, workflows: [String] = [],
        path: String? = ".github/workflows/ci.yml"
    ) -> RunnerRefusal? {
        RunnerRepository(name: "owner/repo", templates: [:], allowsForks: forks, workflows: workflows)
            .refusal(of: RunnerRun(id: 1, event: event, path: path, repository: Self.own, headRepository: head), visibility: .init(visibility: visibility))
    }

    @Test func withoutForksOnlyTheRepositorysOwnCommitsRun() {
        for visibility in ["private", "internal", "public", nil] {
            for event in Self.writers + Self.outsiders {
                #expect(refusal(event, Self.fork, visibility, forks: false) == .fork)
                // GitHub no longer knows the fork of a pull request once it is deleted.
                #expect(refusal(event, nil, visibility, forks: false) == .fork)
            }
            for event in Self.writers { #expect(refusal(event, Self.own, visibility, forks: false) == nil) }
            for event in Self.outsiders {
                #expect(refusal(event, Self.own, visibility, forks: false) == (visibility == "private" ? nil : .event(event)))
            }
        }
    }

    @Test func withForksNothingIsRefusedForWhereItComesFrom() {
        for visibility in ["private", "internal", "public", nil] {
            for event in Self.writers + Self.outsiders {
                for head in [Self.own, Self.fork, nil] { #expect(refusal(event, head, visibility, forks: true) == nil) }
            }
        }
    }

    @Test func onlyTheNamedWorkflowFilesRun() {
        let chosen = [".github/workflows/ci.yml", ".github/workflows/test.yaml"]
        for forks in [false, true] {
            for path in chosen + [".github/workflows/ci.yml@refs/heads/main"] {
                #expect(refusal("push", Self.own, "public", forks: forks, workflows: chosen, path: path) == nil)
            }
            for path in [".github/workflows/release.yml", "ci.yml", ".github/workflows/ci.yml.yml", "dynamic/pages", ""] {
                #expect(refusal("push", Self.own, "public", forks: forks, workflows: chosen, path: path) == .workflow(path))
            }
            #expect(refusal("push", Self.own, "public", forks: forks, workflows: chosen, path: nil) == .workflow(""))
        }
        // The file doesn't make up for the fork.
        #expect(refusal("push", Self.fork, "public", forks: false, workflows: chosen) == .fork)
    }
}

@Suite struct RunnerHoldTests {
    private let github = FakeGitHub()
    private let runner = "swiftvm-linux-7f3a9c"

    private func decide(_ runID: Int? = 7, forks: Bool = false, workflows: [String] = []) async -> RunnerHold.Decision {
        let repository = RunnerRepository(name: "owner/repo", templates: [:], allowsForks: forks, workflows: workflows)
        return await RunnerHold.decide(runID: runID, runner: runner, repository: repository, github: github.client(), clock: ImpatientClock())
    }

    private func isStop(_ decision: RunnerHold.Decision) -> Bool { decision != .go }

    @Test func aJobGoesOnOnceGitHubShowsItOnThisRunner() async {
        github.change { state in
            state.runs = [.init(id: 7)]
            state.jobs = [.init(id: 70, run: 7, status: "in_progress", runner: runner)]
        }
        #expect(await decide() == .go)
    }

    @Test func theGuestsWordForItsRunIsNotEnough() async {
        github.change { state in
            state.runs = [.init(id: 7), .init(id: 8, event: "pull_request", head: 2)]
            // The copy was given the fork's job and names the run of the repository's own.
            state.jobs = [.init(id: 70, run: 7, status: "in_progress", runner: "swiftvm-linux-000000"),
                          .init(id: 80, run: 8, status: "in_progress", runner: runner)]
        }
        #expect(isStop(await decide(7)))
        #expect(await decide(8) == .stop(RunnerRefusal.fork.explanation))
        #expect(isStop(await decide(9)))
        #expect(isStop(await decide(nil)))
    }

    @Test func withoutAnAnswerFromGitHubNothingRuns() async {
        github.change { state in
            state.runs = [.init(id: 7)]
            state.jobs = [.init(id: 70, run: 7, status: "in_progress", runner: runner)]
        }
        let failures: [FakeGitHub.Failure] = [
            { throw URLError(.timedOut) }, { (404, [:], "{}") }, { (500, [:], "") }, { (401, [:], "") },
            { (403, ["Retry-After": "600"], "") }, { (200, [:], "not JSON") }, { (200, [:], #"{"total_count": 0, "jobs": []}"#) },
        ]
        for failure in failures {
            github.change { $0.failure = failure }
            #expect(isStop(await decide()))
            #expect(isStop(await decide(forks: true, workflows: [".github/workflows/ci.yml"])))
        }
    }

    @Test func gitHubMayTakeAMomentToShowTheJob() async {
        github.change { state in
            state.runs = [.init(id: 7)]
            state.jobs = [.init(id: 70, run: 7, status: "in_progress", runner: runner)]
        }
        let asked = Mutex(0)
        github.change { state in
            state.failure = {
                guard asked.withLock({ $0 += 1; return $0 }) > 3 else { throw URLError(.notConnectedToInternet) }
                return nil
            }
        }
        #expect(await decide() == .go)
    }

    @Test func withNothingToCheckASlowGitHubFailsNoJob() async {
        github.change { $0.failure = { throw URLError(.timedOut) } }
        #expect(await decide(forks: true) == .go)
        #expect(await decide(nil, forks: true) == .go)
        #expect(github.change { $0.requests.isEmpty })
    }

    @Test func aRepositoryThatTurnedPublicRefusesOutsidersEvents() async {
        github.change { state in
            state.runs = [.init(id: 7, event: "issue_comment")]
            state.jobs = [.init(id: 70, run: 7, status: "in_progress", runner: runner)]
        }
        #expect(await decide() == .go)
        github.change { $0.visibility = "public" }
        #expect(await decide() == .stop(RunnerRefusal.event("issue_comment").explanation))
        #expect(await decide(forks: true) == .go)
    }
}
