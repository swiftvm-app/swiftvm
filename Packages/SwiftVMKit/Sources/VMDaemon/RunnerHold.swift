import Foundation
import GuestChannel
import SwiftVMProtocol

/// Which of the person's settings keeps a run off this Mac.
enum RunnerRefusal: Equatable {
    /// Its commit is from a fork, or from one that is gone.
    case fork
    /// It was caused by something that people outside a repository can do.
    case event(String)
    /// Its workflow file isn't among the chosen ones.
    case workflow(String)

    /// The reason, with the setting that would let it run.
    var explanation: String {
        switch self {
        case .fork:
            "it comes from a fork. --allow-forks lets such jobs run"
        case .event(let event):
            "anyone can cause “\(ShownText.line(event, limit: 40))” in a repository that others can see. --allow-forks lets such jobs run"
        case .workflow(let path):
            "its workflow file, “\(ShownText.line(path, limit: 120))”, isn't one of those named with --workflow"
        }
    }
}

extension RunnerRepository {
    /// The events that only someone who may write to a repository can cause, for a commit of its own.
    private static let ownEvents: Set<String> = [
        "push", "pull_request", "workflow_dispatch", "schedule", "release", "repository_dispatch",
    ]

    /// The rule: the setting that keeps `run` off this Mac, or `nil` if it may run here. What isn't known
    /// of a run counts against it.
    func refusal(of run: RunnerRun, visibility: RunnerVisibility) -> RunnerRefusal? {
        if !allowsForks {
            guard let head = run.headRepository, head == run.repository else { return .fork }
            // Someone who only writes a comment, say, brings no fork along, and still has a say in what runs.
            guard visibility.isPrivate || Self.ownEvents.contains(run.event) else { return .event(run.event) }
        }
        if !workflows.isEmpty {
            let path = run.path ?? ""
            guard workflows.contains(String(path.prefix { $0 != "@" })) else { return .workflow(path) }
        }
        return nil
    }

    /// Whether there is anything to ask GitHub about a job before it runs. With forks allowed and no
    /// workflow files chosen, every job may run.
    var checksRuns: Bool { !allowsForks || !workflows.isEmpty }
}

/// Decides whether the job that a runner was given may run.
///
/// GitHub picks the job, and nothing can be said to it about which. So a runner holds each job before
/// anything of it has run, says which run it belongs to, and waits for the answer.
enum RunnerHold {
    enum Decision: Equatable {
        case go
        /// The job must not run. All that stops it for certain is the copy losing its power: a runner
        /// whose hook fails still runs the steps that always run.
        case stop(String)
    }

    /// How long the answer may take. GitHub's list of jobs can be a little behind.
    static let patience: Duration = .seconds(120)
    private static let pause: Duration = .seconds(5)

    /// - Parameters:
    ///   - runID: What the guest says it was given. That alone is no reason to let it run: GitHub has to
    ///     show a job of that run on this very runner.
    ///   - runner: The name the copy is registered under.
    static func decide(
        runID: Int?, runner: String, repository: RunnerRepository, github: RunnerGitHub, clock: any Clock<Duration> = ContinuousClock()
    ) async -> Decision {
        guard repository.checksRuns else { return .go }
        guard let runID else { return .stop("the copy didn't say which run it was given") }
        return await wait(for: runID, runner: runner, repository: repository, github: github, clock: clock)
    }

    private static func wait<C: Clock<Duration>>(
        for runID: Int, runner: String, repository: RunnerRepository, github: RunnerGitHub, clock: C
    ) async -> Decision {
        let deadline = clock.now.advanced(by: patience)
        while true {
            // A question that fails is asked again until the time is up. None of them is a yes.
            if let decision = try? await answer(for: runID, runner: runner, repository: repository, github: github) { return decision }
            guard clock.now < deadline, (try? await clock.sleep(for: pause)) != nil else {
                return .stop("GitHub didn't confirm within two minutes which job it is")
            }
        }
    }

    /// `nil` while GitHub doesn't show the job on this runner yet.
    private static func answer(
        for runID: Int, runner: String, repository: RunnerRepository, github: RunnerGitHub
    ) async throws -> Decision? {
        guard try await github.jobs(ofRun: runID).contains(where: { $0.runnerName == runner }) else { return nil }
        let run = try await github.run(runID)
        if let refusal = try await repository.refusal(of: run, visibility: github.visibility()) { return .stop(refusal.explanation) }
        return .go
    }
}
