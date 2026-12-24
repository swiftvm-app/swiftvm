import Foundation
import SwiftVMProtocol
import Testing
@testable import VMDaemon

@MainActor
@Suite(.timeLimit(.minutes(1))) struct RunnerServiceTests {
    private let github = FakeGitHub()
    private let machines = FakeRunnerMachines()
    private let clock = ManualTime()
    private let service: RunnerService
    private let events = Events()

    @MainActor private final class Events {
        var all: [RunnerEvent] = []
        var ended: Int32? { all.last?.ended }
        func says(_ text: String) -> Bool { all.contains { $0.message.contains(text) } }
        func count(_ text: String) -> Int { all.count { $0.message.contains(text) } }
    }

    init() {
        let (github, machines) = (github, machines)
        // The service doesn't keep the machines, and may still be at work when a test is over.
        service = RunnerService(machines: machines, directory: URL(fileURLWithPath: "/dev/null"), keychain: FakeKeychain().keychain, time: clock.time) { repository, _ in withExtendedLifetime(machines) { github.client(repository) } }
    }

    private func serve(
        _ templates: [String: String] = ["linux": "CI Linux"], forks: Bool = false, workflows: [String] = []
    ) -> RunnerSession {
        let repository = RunnerRepository(name: "owner/repo", templates: templates, allowsForks: forks, workflows: workflows)
        return service.serve(RunnerRequest(repositories: [repository], token: FakeGitHub.token)) { [events] in events.all.append($0) }
    }

    /// Waits for what the service's tasks bring about. The suite's time limit ends a wait in vain.
    private func until(_ condition: () -> Bool) async {
        while !condition(), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
    }

    /// Waits for something that may take another look at GitHub. One that falls together with a look the
    /// service takes by itself, as after a copy, is left out.
    private func untilSeen(_ condition: () -> Bool) async {
        await until {
            if condition() { return true }
            if clock.isAwaited(.seconds(15)) { clock.advance(.seconds(15)) }
            return false
        }
    }

    /// Lets the service look at GitHub once more, and waits until it has. It waits between two looks, and
    /// time that passed before it did would pass it by.
    private func look(after wait: Duration = .seconds(15)) async {
        await until { clock.isAwaited(.seconds(15)) }
        clock.advance(wait)
        await until { clock.isAwaited(.seconds(15)) || events.ended != nil }
        await settle()
    }

    /// For showing that nothing more happens.
    private func settle() async { try? await Task.sleep(for: .milliseconds(60)) }

    private func queue(_ id: Int, run: Int? = nil, name: String = "build", labels: [String] = ["swiftvm-linux"], event: String = "push", head: Int? = 1) {
        github.change { state in
            state.runs.append(.init(id: run ?? id, event: event, head: head))
            state.jobs.append(.init(id: id, run: run ?? id, name: name, labels: labels))
        }
    }

    /// GitHub gives the job to the runner of the current copy.
    private func give(_ id: Int, to copy: FakeRunnerMachines.Copy) {
        github.change { state in
            let index = state.jobs.firstIndex { $0.id == id }!
            state.jobs[index].status = "in_progress"
            state.jobs[index].runner = copy.name
        }
    }

    private func complete(_ id: Int) {
        github.change { state in state.jobs[state.jobs.firstIndex { $0.id == id }!].status = "completed" }
    }

    /// Waits for a copy whose runner GitHub knows and which has been told who it is.
    private func registeredCopy(_ number: Int = 1) async -> FakeRunnerMachines.Copy {
        await untilSeen { machines.made.count >= number && machines.made[number - 1].configuration != nil }
        return machines.made[number - 1]
    }

    // MARK: A job

    @Test func aJobRunsInACopyOfItsOwnOnceItIsConfirmed() async {
        queue(1)
        let session = serve()
        let copy = await registeredCopy()
        #expect(copy.configuration == "configuration-of-\(copy.name)")
        #expect(copy.name.hasPrefix("swiftvm-linux-"))
        // Nothing was let go before GitHub shows the job on this copy.
        #expect(copy.answers.all.isEmpty)
        give(1, to: copy)
        copy.ask(1)
        await until { copy.answers.all == ["go"] }
        await until { events.says("build: running in \(copy.name)") }

        complete(1)
        copy.endRunner()
        await until { events.says("build: finished. \(copy.name) is deleted") }
        #expect(copy.isDeleted)
        #expect(github.change { $0.runners.isEmpty })
        service.finish(session)
        await until { events.ended == 0 }
        #expect(!service.isServing)
    }

    @Test func aRunThatIsDeletedEndsItsCopyAndHoldsNothingUp() async {
        queue(1)
        _ = serve(["linux": "CI Linux", "macOS": "CI macOS"])
        let copy = await registeredCopy()
        give(1, to: copy)
        copy.ask(1)
        await until { events.says("build: running in \(copy.name)") }
        // The job is over, its runner hangs, and someone deletes the run.
        github.change { ($0.runs, $0.jobs) = ([], []) }
        queue(2, labels: ["swiftvm-macos"])
        await look()
        #expect(machines.made.count == 2 && !copy.isDeleted)
        #expect(!events.says("doesn't let this sign-in"))
        await look(after: .seconds(300))
        await until { copy.isDeleted }
    }

    @Test func aForksJobLosesItsCopyAndNeverGetsAYes() async {
        queue(2)
        _ = serve()
        let copy = await registeredCopy()
        // GitHub hands the runner to a fork's older job.
        queue(1, name: "stranger", event: "pull_request", head: 2)
        give(1, to: copy)
        copy.ask(1)
        await until { copy.isDeleted }
        #expect(copy.answers.all.isEmpty)
        await until { events.says("stranger: stopped before any of it ran: it comes from a fork. --allow-forks") }
        // The repository's own job still gets its copy.
        let second = await registeredCopy(2)
        #expect(second.name != copy.name)
    }

    @Test func aCopyWhoseHoldIsLostIsDeleted() async {
        queue(1)
        _ = serve()
        let copy = await registeredCopy()
        give(1, to: copy)
        copy.hold.continuation.finish()
        await until { copy.isDeleted }
        #expect(copy.answers.all.isEmpty)
    }

    @Test func aJobThatRunsWithoutAskingIsStopped() async {
        queue(1)
        _ = serve()
        let copy = await registeredCopy()
        give(1, to: copy)
        await look()
        await look(after: .seconds(100))
        #expect(!copy.isDeleted)
        await look(after: .seconds(20))
        await until { copy.isDeleted }
        #expect(events.says("it didn't ask whether it may run"))
    }

    @Test func aJobThatASettingHoldsBackIsNamedOnce() async {
        queue(1, name: "stranger", event: "pull_request", head: 2)
        queue(2, name: "other")
        github.change { $0.runs[1].path = ".github/workflows/release.yml" }
        _ = serve(workflows: [".github/workflows/ci.yml"])
        await until { events.says("other") }
        await look()
        await look()
        #expect(events.count("stranger: not run, because it comes from a fork. --allow-forks") == 1)
        #expect(events.count("other: not run") == 1)
        #expect(events.says("--workflow"))
        #expect(machines.made.isEmpty)
    }

    @Test func aRepositoryThatTurnsPublicIsServedUnderTheSameSettings() async {
        _ = serve()
        await until { events.says("Serving") }
        github.change { $0.visibility = "public" }
        queue(1, name: "comment", event: "issue_comment")
        await look()
        await until { events.says("comment: not run") }
        #expect(machines.made.isEmpty)
        queue(2)
        await look()
        _ = await registeredCopy()
    }

    @Test func onlyJobsThatAskForNothingElseAreTaken() async {
        queue(1, labels: ["self-hosted", "Linux"])
        queue(2, labels: ["swiftvm-linux", "gpu"])
        queue(3, labels: ["swiftvm-macos"])
        queue(4, labels: ["ubuntu-latest"])
        queue(5, labels: ["self-hosted", "swiftvm-linux"])
        _ = serve()
        await until { events.says("Serving") }
        await look()
        #expect(machines.made.isEmpty)
        queue(6, labels: ["SwiftVM-Linux"])
        await look()
        _ = await registeredCopy()
    }

    @Test func gitHubIsToldOfNoLabelThatOtherRunnersHaveToo() async throws {
        queue(1)
        _ = serve()
        _ = await registeredCopy()
        let body = try #require(github.change { $0.requests.first { $0.httpMethod == "POST" }?.httpBody })
        let registration = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(registration["labels"] as? [String] == ["swiftvm-linux"])
    }

    @Test func aJobIsLeftAloneAfterThreeCopiesCameToNothing() async {
        queue(1)
        machines.startProblem = RunnerProblem("it never came up")
        _ = serve()
        await until { events.says("left alone after 3 copies") }
        await look()
        await look()
        #expect(machines.made.count == 3)
        #expect(machines.made.allSatisfy { $0.isDeleted })
    }

    @Test func aTokenThatMayNotRegisterRunnersMakesNoCopiesForEver() async {
        github.change { $0.refusesToRegister = true }
        queue(1)
        _ = serve()
        await untilSeen { events.says("left alone after 3 copies") }
        #expect(events.says("Administration (write)"))
        await look()
        #expect(machines.made.count == 3)
    }

    @Test func aTemplateThatIsGoneHoldsUpNoOtherRepository() async {
        machines.templates["Other Linux"] = 8 << 30
        _ = service.serve(RunnerRequest(repositories: [
            RunnerRepository(name: "owner/one", templates: ["linux": "CI Linux"]),
            RunnerRepository(name: "owner/two", templates: ["linux": "Other Linux"]),
        ], token: FakeGitHub.token)) { [events] in events.all.append($0) }
        machines.freeDisk = 29_000_000_000
        queue(1)
        await untilSeen { events.count("less than 30 GB is free") == 2 }
        machines.templates["CI Linux"] = nil
        machines.freeDisk = 500_000_000_000
        await untilSeen { machines.made.count == 1 }
    }

    @Test func aGuestWhoseClockIsWrongIsNeverRegistered() async {
        queue(1)
        machines.clockOffset = 7200
        machines.canSetClock = false
        _ = serve()
        await until { events.says("left alone") }
        #expect(events.says("clock"))
        #expect(github.change { $0.registered.isEmpty })

        machines.canSetClock = true
        queue(2)
        await look()
        _ = await registeredCopy(4)
        #expect(github.change { $0.registered.count } == 1)
    }

    // MARK: Runners without a job

    @Test func aCopyThatGotNoJobGoesUnlessGitHubSaysItIsBusy() async {
        queue(1)
        _ = serve()
        let copy = await registeredCopy()
        // Another runner took the job, and this one was given one that the list doesn't show yet.
        github.change { $0.jobs[0].status = "in_progress"; $0.jobs[0].runner = "elsewhere" }
        await look()
        #expect(!copy.isDeleted)
        github.change { $0.isBusy = true }
        await look()
        #expect(!copy.isDeleted)
        github.change { $0.isBusy = false }
        await look()
        await until { copy.isDeleted }
        #expect(github.change { $0.runners.isEmpty })
    }

    @Test func aRunnerThatOutlivesItsJobIsDeletedAfterFiveMinutes() async {
        queue(1)
        _ = serve()
        let copy = await registeredCopy()
        give(1, to: copy)
        copy.ask(1)
        await until { !copy.answers.all.isEmpty }
        complete(1)
        await look()
        await look(after: .seconds(290))
        #expect(!copy.isDeleted)
        await look()
        await until { copy.isDeleted }
    }

    // MARK: Stopping

    @Test func theFirstStopWaitsForTheJobAndAHangUpDoesNot() async {
        queue(1)
        let session = serve()
        let copy = await registeredCopy()
        give(1, to: copy)
        copy.ask(1)
        await until { !copy.answers.all.isEmpty }
        queue(2)
        service.finish(session)
        await look()
        #expect(!copy.isDeleted && events.ended == nil)
        complete(1)
        copy.endRunner()
        await until { events.ended == 0 }
        // The second job was never begun.
        #expect(machines.made.count == 1)

        let other = serve()
        let second = await registeredCopy(2)
        give(2, to: second)
        second.ask(2)
        await until { !second.answers.all.isEmpty }
        service.hangUp(other)
        await until { !service.isServing }
        #expect(second.isDeleted)
    }

    @Test func stoppingEndsACopyThatIsStillBeingMade() async {
        queue(1)
        machines.duringStart = { while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) } }
        let session = serve()
        await until { !machines.made.isEmpty }
        service.finish(session)
        await until { events.ended == 0 }
        #expect(machines.made[0].isDeleted)
        #expect(github.change { $0.registered.isEmpty })
    }

    @Test func stoppingEndsARunnerThatWaitsForAJobButNotOneThatJustGotOne() async {
        queue(1)
        let session = serve()
        let copy = await registeredCopy()
        github.change { $0.isBusy = true }
        service.finish(session)
        await settle()
        #expect(!copy.isDeleted && events.ended == nil)
        github.change { $0.isBusy = false }
        await untilSeen { events.ended == 0 }
        #expect(copy.isDeleted)
        #expect(github.change { $0.runners.isEmpty })
    }

    @Test func stoppingWhileGitHubIsLeftAloneTakesNoNewJobEither() async {
        queue(1)
        let session = serve()
        let copy = await registeredCopy()
        github.change { $0.failure = { throw URLError(.timedOut) } }
        await untilSeen { service.sessions.first?.sources.first?.nextPoll != nil }
        github.change { $0.failure = nil }
        service.finish(session)
        // No time passes, so nobody looks at GitHub again.
        await until { copy.isDeleted }
        #expect(github.change { $0.runners.isEmpty })
    }

    // MARK: Limits

    @Test func aMacCopyWaitsForOneOfTwoMacGuestsToStop() async {
        queue(1, labels: ["swiftvm-macos"])
        machines.resources.macOSGuests = 2
        _ = serve(["macOS": "CI macOS"])
        await until { events.says("two macOS guests are running") }
        await look()
        #expect(machines.made.isEmpty)
        #expect(events.count("two macOS guests are running") == 1)
        machines.resources.macOSGuests = 1
        await look()
        _ = await registeredCopy()
    }

    @Test func aCopyThatMacOSWontStartIsTriedAgainLaterAndNotCounted() async {
        queue(1, labels: ["swiftvm-macos"])
        machines.startProblem = RunnerMustWait(reason: "macOS runs no more macOS guests")
        _ = serve(["macOS": "CI macOS"])
        await until { machines.made.count == 1 && machines.made[0].isDeleted }
        for number in 2...5 {
            await look()
            #expect(machines.made.count == number - 1)
            await look(after: .seconds(60))
            await untilSeen { machines.made.count == number }
            await until { machines.made[number - 1].isDeleted }
        }
        #expect(!events.says("left alone"))
    }

    @Test func aFullDiskOrTooLittleMemoryStartsNothing() async {
        queue(1)
        machines.freeDisk = 29_000_000_000
        _ = serve()
        await until { events.says("less than 30 GB is free") }
        machines.freeDisk = 100_000_000_000
        machines.resources.freeMemory = 7 << 30
        await look()
        await untilSeen { events.says("too little memory") }
        #expect(machines.made.isEmpty)
        machines.resources.freeMemory = 8 << 30
        await look()
        let copy = await registeredCopy()
        // The person's machines share that disk.
        machines.freeDisk = 4_000_000_000
        await look()
        await until { copy.isDeleted }
    }

    @Test func eachSystemRunsOneJobAndCopiesInTheMakingCountAsMemory() async {
        queue(1)
        queue(2)
        queue(3, labels: ["swiftvm-windows"])
        machines.resources.freeMemory = 12 << 30
        machines.duringStart = { [clock] in try? await clock.time.sleep(.seconds(30)) }
        _ = serve(["linux": "CI Linux", "windows": "CI Windows"])
        await until { events.says("too little memory") }
        #expect(machines.made.count <= 1)
        machines.resources.freeMemory = 64 << 30
        await look()
        await untilSeen { machines.made.count == 2 }
        await look()
        #expect(machines.made.count == 2)
    }

    @Test func whatKeepsTwoSystemsWaitingIsSaidOnceForEach() async {
        queue(1)
        queue(2, labels: ["swiftvm-macos"])
        machines.freeDisk = 29_000_000_000
        _ = serve(["linux": "CI Linux", "macOS": "CI macOS"])
        await until { events.count("less than 30 GB is free") == 2 }
        await look()
        await look()
        #expect(events.count("less than 30 GB is free") == 2)
    }

    // MARK: Trouble with GitHub

    @Test func anOutageIsSaidOnceAndTakesNoTries() async {
        _ = serve()
        await until { events.says("Serving") }
        queue(1)
        github.change { $0.failure = { throw URLError(.notConnectedToInternet) } }
        await look()
        // Twice as long each time.
        var asked = github.change { $0.requests.count }
        clock.advance(.seconds(10))
        await settle()
        #expect(github.change { $0.requests.count } == asked)
        for wait in [15, 30, 60, 120, 240, 300, 300] {
            await look(after: .seconds(wait))
            asked = github.change { $0.requests.count }
        }
        #expect(events.count("GitHub can't be reached") == 1)
        github.change { $0.failure = nil }
        await look(after: .seconds(300))
        await untilSeen { events.says("GitHub answers again") }
        _ = await registeredCopy()
    }

    @Test func anOutageWhileACopyIsMadeTakesNoTries() async {
        queue(1)
        machines.duringStart = { [github] in github.change { $0.failure = { throw URLError(.timedOut) } } }
        _ = serve()
        for number in 1...4 {
            await untilSeen { machines.made.count == number && machines.made[number - 1].isDeleted }
            github.change { $0.failure = nil }
        }
        machines.duringStart = nil
        _ = await registeredCopy(5)
        #expect(!events.says("left alone"))
    }

    @Test func aRunnerThatCannotBeCheckedIsWaitedFor() async {
        queue(1)
        github.change { $0.listsChecksums = false }
        _ = serve()
        await untilSeen { events.says("no runner for Linux on ARM64 with a checksum") }
        for _ in 1...4 { await look(after: .seconds(300)) }
        #expect(machines.made.isEmpty)
        #expect(!events.says("left alone") && events.ended == nil)
        github.change { $0.listsChecksums = true }
        await look(after: .seconds(300))
        _ = await registeredCopy()
    }

    @Test func afterTheSignInIsRefusedTheRunningJobFinishesAndNothingStarts() async {
        queue(1)
        _ = serve()
        let copy = await registeredCopy()
        give(1, to: copy)
        copy.ask(1)
        await until { !copy.answers.all.isEmpty }
        queue(2)
        github.change { $0.failure = { (401, [:], "{}") } }
        await look()
        #expect(events.says("no longer takes the sign-in"))
        #expect(!copy.isDeleted && events.ended == nil)
        copy.endRunner()
        await until { events.ended == 1 }
        #expect(events.all.last?.message.contains("gh auth login") == true)
        #expect(machines.made.count == 1)
    }

    @Test func aSignInThatIsRefusedWhileACopyIsMadeEndsTheSessionAtOnce() async {
        machines.duringStart = { [github] in github.change { $0.failure = { (401, [:], "{}") } } }
        queue(1)
        _ = serve()
        await until { events.ended == 1 }
        #expect(machines.copies.isEmpty)
    }

    @Test func whatIsWrongAtTheStartEndsTheSession() async {
        let cases: [(FakeGitHub.Failure?, [String: String], String)] = [
            ({ (401, [:], "") }, ["linux": "CI Linux"], "gh auth login"),
            ({ (404, [:], "") }, ["linux": "CI Linux"], "read access"),
            (nil, ["linux": "Gone"], "Gone"),
            (nil, [:], "--linux"),
        ]
        for (failure, templates, message) in cases {
            events.all = []
            github.change { $0.failure = failure }
            _ = serve(templates)
            await until { events.ended != nil }
            #expect(events.ended == 1)
            #expect(events.says(message), "\(message)")
        }
        #expect(!service.isServing)
    }

    @Test func oneRepositoryIsServedOnce() async {
        _ = serve()
        await until { events.says("Serving") }
        _ = serve()
        await until { events.ended == 1 }
        #expect(events.says("“owner/repo” is served already"))
        #expect(service.isServing)
    }

    @Test func noEventHasTheToken() async {
        queue(1)
        _ = serve()
        _ = await registeredCopy()
        for status in [403, 422, 500, 401] {
            github.change { $0.failure = { (status, [:], #"{"message": "\#(FakeGitHub.token)"}"#) } }
            await look(after: .seconds(300))
        }
        await untilSeen { events.ended != nil }
        #expect(!events.says(FakeGitHub.token))
    }
}
