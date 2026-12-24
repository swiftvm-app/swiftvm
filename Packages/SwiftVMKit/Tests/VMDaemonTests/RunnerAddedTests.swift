import Foundation
import SwiftVMProtocol
import Synchronization
import Testing
@testable import VMDaemon

/// Repositories that are served in the background.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct RunnerAddedTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    private let github = FakeGitHub()
    private let machines = FakeRunnerMachines()
    private let clock = ManualTime()
    private let keychain = FakeKeychain()
    private let service: RunnerService
    private var file: URL { directory.appending(path: "runners.json") }

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let (github, machines) = (github, machines)
        // The service doesn't keep the machines, and may still be at work when a test is over.
        service = RunnerService(machines: machines, directory: directory, keychain: keychain.keychain, time: clock.time) { repository, token in
            // One that nobody signed in to GitHub with mustn't be sent there.
            withExtendedLifetime(machines) { token.isEmpty ? .init(repository: repository, token: token) { _ in throw URLError(.badURL) } : github.client(repository) }
        }
    }

    /// The daemon after this one.
    private func nextService() -> RunnerService {
        let (github, machines) = (github, machines)
        return RunnerService(machines: machines, directory: directory, keychain: keychain.keychain, time: clock.time) { repository, _ in
            withExtendedLifetime(machines) { github.client(repository) }
        }
    }

    private func add(forks: Bool = false, workflows: [String] = [], token: String? = FakeGitHub.token) async throws {
        let repository = RunnerRepository(name: "owner/repo", templates: ["linux": "CI Linux"], allowsForks: forks, workflows: workflows)
        _ = try await service.add(repository, token: token)
    }

    private var shown: RunnerSnapshot.Repository? { service.snapshot.repositories.first }

    private func until(_ condition: () -> Bool) async {
        while !condition(), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
    }

    /// Waits for something that may take another look at GitHub.
    private func untilSeen(_ condition: () -> Bool) async {
        await until {
            if condition() { return true }
            if clock.isAwaited(.seconds(15)) { clock.advance(.seconds(15)) }
            return false
        }
    }

    /// For showing that nothing more happens.
    private func settle() async { try? await Task.sleep(for: .milliseconds(60)) }

    private func queue(_ id: Int, name: String = "build", event: String = "push", head: Int? = 1) {
        github.change { state in
            state.runs.append(.init(id: id, event: event, head: head))
            state.jobs.append(.init(id: id, run: id, name: name))
        }
    }

    private func give(_ id: Int, to copy: FakeRunnerMachines.Copy) {
        github.change { state in
            let index = state.jobs.firstIndex { $0.id == id }!
            state.jobs[index].status = "in_progress"
            state.jobs[index].runner = copy.name
        }
    }

    private func registeredCopy(_ number: Int = 1) async -> FakeRunnerMachines.Copy {
        await untilSeen { machines.made.count >= number && machines.made[number - 1].configuration != nil }
        return machines.made[number - 1]
    }

    // MARK: What is saved

    @Test func theListOutlivesTheDaemonAndHasNoToken() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try await add(workflows: [".github/workflows/ci.yml"])
        #expect(keychain.tokens.withLock { $0 } == ["owner/repo": FakeGitHub.token])
        #expect(try !String(contentsOf: file, encoding: .utf8).contains(FakeGitHub.token))

        let next = nextService()
        next.resume()
        #expect(next.snapshot.repositories.map(\.settings) == service.snapshot.repositories.map(\.settings))
        queue(1)
        await until { machines.made.first?.configuration != nil || { clock.advance(.seconds(15)); return false }() }
        #expect(next.snapshot.repositories.first?.jobs.first?.name == "build")
    }

    @Test func aListWithKeysMissingOpensWithTheTemplatesThereAre() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data(#"{"repositories": [{"name": "owner/repo", "color": "blue"}]}"#.utf8).write(to: file)
        machines.templates["runner-windows"] = 8 << 30
        service.resume()
        #expect(shown?.settings == RunnerRepository(name: "owner/repo", templates: ["windows": "runner-windows"]))
    }

    @Test(arguments: [
        #"{"repositories": ["#, #"{"repositories": [{"name": "owner/repo/../../user"}]}"#,
        #"{"repositories": [{"name": "owner/repo"}, {"name": "Owner/Repo"}]}"#,
    ])
    func aDamagedListServesNothingAndStaysUntilTheNextAdd(list: String) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data(list.utf8).write(to: file)
        service.resume()
        #expect(service.snapshot.repositories.isEmpty && !service.isServing)
        #expect(service.snapshot.problem?.contains("runners.json") == true)
        await #expect(throws: RunnerProblem.self) { try await service.remove("owner/repo") }
        #expect(try String(contentsOf: file, encoding: .utf8) == list)
        try await add()
        #expect(service.snapshot.problem == nil && service.isServing)
    }

    @Test func aTokenThatGitHubRefusesIsNotSaved() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        github.change { $0.failure = { (401, [:], "") } }
        await #expect(throws: RunnerGitHubError.signInRefused) { try await add() }
        await #expect(throws: RunnerProblem.self) { try await add(token: nil) }
        #expect(keychain.tokens.withLock { $0.isEmpty } && !service.isServing)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    // MARK: Removing

    @Test func removingDeletesTheTokenAndLetsTheJobFinish() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        queue(1)
        try await add()
        let copy = await registeredCopy()
        #expect(shown?.jobs.count == 1 && shown?.queuedJobs == 0)
        give(1, to: copy)
        copy.ask(1)
        await until { copy.answers.all == ["go"] }
        queue(2)
        try await add()
        await until { shown?.queuedJobs == 1 }
        #expect(try await service.remove("Owner/Repo"))
        #expect(shown?.queuedJobs == 0)
        #expect(keychain.tokens.withLock { $0.isEmpty })
        #expect(shown?.isRemoved == true && service.isServing)
        await settle()
        #expect(!copy.isDeleted)
        copy.endRunner()
        await untilSeen { !service.isServing }
        #expect(copy.isDeleted && machines.made.count == 1)
        let next = nextService()
        next.resume()
        #expect(!next.isServing)
    }

    @Test func aTokenThatCouldNotBeDeletedGoesWithTheNextRemoval() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        queue(1)
        try await add()
        let copy = await registeredCopy()
        give(1, to: copy)
        copy.ask(1)
        await until { copy.answers.all == ["go"] }
        keychain.problem.withLock { $0 = RunnerProblem("The keychain is locked") }
        await #expect(throws: RunnerProblem.self) { try await service.remove("owner/repo") }
        #expect(!keychain.tokens.withLock { $0.isEmpty })
        keychain.problem.withLock { $0 = nil }
        // The job is still running.
        #expect(try await service.remove("owner/repo"))
        #expect(keychain.tokens.withLock { $0.isEmpty })
        await #expect(throws: RunnerProblem.self) { try await service.remove("owner/repo") }
    }

    @Test func removingAgainChangesTheStartAtLoginThatCouldNotBeChanged() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try await add()
        service.onAddedChange = { throw RunnerProblem("The disk is full") }
        await #expect(throws: RunnerProblem.self) { try await service.remove("owner/repo") }
        var isChanged = false
        service.onAddedChange = { isChanged = true }
        await #expect(throws: RunnerProblem.self) { try await service.remove("owner/repo") }
        #expect(isChanged)
    }

    // MARK: Whose jobs run

    @Test func turningForksOffCountsForACopyThatIsAskedAlready() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        queue(1, name: "stranger", event: "pull_request", head: 2)
        try await add(forks: true)
        let copy = await registeredCopy()
        try await add(token: nil)
        give(1, to: copy)
        copy.ask(1)
        await until { copy.isDeleted }
        #expect(copy.answers.all.isEmpty)
        await until { shown?.heldBack != nil }
        #expect(shown?.heldBack?.job == "stranger" && shown?.heldBack?.option == "--allow-forks")
    }

    @Test func turningForksOffWhileGitHubIsAskedCountsToo() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        queue(1, name: "stranger", event: "pull_request", head: 2)
        // With a workflow named there is something to ask.
        try await add(forks: true, workflows: [".github/workflows/ci.yml"])
        let copy = await registeredCopy()
        // GitHub doesn't show the job on the copy yet, so the question is asked again and again.
        copy.ask(1)
        await until { clock.isAwaited(.seconds(5)) }
        try await add(workflows: [".github/workflows/ci.yml"], token: nil)
        give(1, to: copy)
        await until { if copy.isDeleted { return true }; clock.advance(.seconds(5)); return false }
        #expect(copy.answers.all.isEmpty)
    }

    @Test(arguments: [true, false]) func aCopyOfTheOldTemplateTakesNoJob(isGitHubThere: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        machines.templates["Other"] = 8 << 30
        queue(1)
        try await add()
        let copy = await registeredCopy()
        if !isGitHubThere { github.change { $0.failure = { throw URLError(.notConnectedToInternet) } } }
        _ = try await service.add(RunnerRepository(name: "owner/repo", templates: ["linux": "Other"]), token: nil)
        if !isGitHubThere {
            await settle()
            #expect(!copy.isDeleted)
            github.change { $0.failure = nil }
        }
        // The job still waits, and gets a copy of the other one.
        _ = await registeredCopy(2)
        #expect(copy.isDeleted && github.change { $0.runners[copy.name] } == nil)
    }

    @Test func settingsChangeWithoutGitHubAndKeepTheToken() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try await add(forks: true)
        github.change { $0.failure = { throw URLError(.notConnectedToInternet) } }
        try await add(token: nil)
        #expect(shown?.settings.allowsForks == false)
        #expect(keychain.tokens.withLock { $0.count } == 1)
    }

    // MARK: Trouble

    @Test func aRefusedTokenStopsTheQuestionsUntilTheNextAdd() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        queue(1)
        try await add()
        let copy = await registeredCopy()
        give(1, to: copy)
        copy.ask(1)
        await until { !copy.answers.all.isEmpty }
        github.change { $0.failure = { (401, [:], "") } }
        await untilSeen { shown?.problems.contains { $0.contains("runner add owner/repo") } == true }
        #expect(!copy.isDeleted && service.isServing)
        copy.endRunner()
        await until { copy.isDeleted }
        await settle()
        let asked = github.change { $0.requests.count }
        for _ in 1...20 { clock.advance(.seconds(300)); await Task.yield() }
        await settle()
        #expect(github.change { $0.requests.count } == asked)

        github.change { $0.failure = nil }
        queue(2)
        try await add()
        #expect(shown?.problems.isEmpty == true)
        _ = await registeredCopy(2)
    }

    @Test func whatGitHubSaysToAnOldTokenIsNotHeldAgainstTheNewOne() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (github, machines) = (github, machines)
        let isHeld = Mutex(false)
        let isAsked = Mutex(false)
        let service = RunnerService(machines: machines, directory: directory, keychain: keychain.keychain, time: clock.time) { repository, token in
            guard token == "old" else { return github.client(repository) }
            return RunnerGitHub(repository: repository, token: token, send: { request in
                guard isHeld.withLock({ $0 }) else { return try github.answer(request) }
                isAsked.withLock { $0 = true }
                // Until the question is called off, for the sake of the new token.
                try? await Task.sleep(for: .seconds(30))
                return (Data(), HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!)
            })
        }
        let repository = RunnerRepository(name: "owner/repo", templates: ["linux": "CI Linux"])
        _ = try await service.add(repository, token: "old")
        await until { clock.isAwaited(.seconds(15)) }
        isHeld.withLock { $0 = true }
        await untilSeen { isAsked.withLock { $0 } }
        _ = try await service.add(repository, token: "new")
        await settle()
        #expect(service.snapshot.repositories.first?.problems.isEmpty == true)
    }

    @Test func aCopyThatAskedWithTheOldTokenDoesNotHoldUpTheNewOne() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (github, machines) = (github, machines)
        let isAsked = Mutex(false)
        let isAnswered = Mutex(false)
        let service = RunnerService(machines: machines, directory: directory, keychain: keychain.keychain, time: clock.time) { repository, token in
            guard token == "old" else { return github.client(repository) }
            return RunnerGitHub(repository: repository, token: token, send: { request in
                guard request.httpMethod == "POST" else { return try github.answer(request) }
                isAsked.withLock { $0 = true }
                // The answer comes although nobody waits for it any more.
                await Task.detached { while !isAnswered.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(2)) } }.value
                return (Data(), HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "600"])!)
            })
        }
        queue(1)
        let repository = RunnerRepository(name: "owner/repo", templates: ["linux": "CI Linux"])
        _ = try await service.add(repository, token: "old")
        await untilSeen { isAsked.withLock { $0 } }
        _ = try await service.add(repository, token: "new")
        // The new token has had its first look at GitHub by then.
        await until { clock.isAwaited(.seconds(15)) }
        await settle()
        isAnswered.withLock { $0 = true }
        await until { machines.made[0].isDeleted }
        await settle()
        #expect(service.snapshot.repositories.first?.problems.isEmpty == true)
    }

    @Test func oneRefusalIsAskedAboutAgainAndNoJobIsTakenMeanwhile() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        queue(1)
        try await add()
        let copy = await registeredCopy()
        github.change { $0.failure = { (401, [:], "") } }
        await untilSeen { shown?.problems.contains { $0.contains("asks again") } == true }
        github.change { $0.failure = nil }
        await until { copy.isDeleted && service.copies.isEmpty }
        let asked = github.change { $0.requests.count }
        for _ in 1..<20 {
            await until { clock.isAwaited(.seconds(15)) }
            clock.advance(.seconds(15))
        }
        await until { clock.isAwaited(.seconds(15)) }
        #expect(github.change { $0.requests.count } == asked && machines.made.count == 1)
        _ = await registeredCopy(2)
        #expect(shown?.problems.isEmpty == true)
    }

    @Test func aKeychainThatRefusesIsShownAndTriedAgain() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try await add()
        keychain.problem.withLock { $0 = RunnerProblem("The keychain is locked") }
        let next = nextService()
        next.resume()
        await until { next.snapshot.repositories.first?.problems.isEmpty == false }
        #expect(next.snapshot.repositories.first?.problems.contains { $0.contains("The keychain is locked") } == true)
        #expect(next.isServing)
        keychain.problem.withLock { $0 = nil }
        _ = try await next.add(RunnerRepository(name: "owner/repo", templates: ["linux": "CI Linux"]), token: nil)
        await until { next.snapshot.repositories.first?.problems.isEmpty == true }
    }

    @Test func aTemplateThatIsGoneIsNamed() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try await add()
        #expect(shown?.problems.isEmpty == true)
        machines.templates["CI Linux"] = nil
        #expect(shown?.problems.contains { $0.contains("CI Linux") } == true)
        queue(1)
        await untilSeen { shown?.waiting.contains { $0.contains("CI Linux") } == true }
        #expect(machines.made.isEmpty)
        machines.templates["CI Linux"] = 8 << 30
        _ = await registeredCopy()
    }

    // MARK: Next to `serve`

    @Test func oneRepositoryIsServedInOnePlace() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = RunnerRepository(name: "Owner/Repo", templates: ["linux": "CI Linux"])
        var events: [RunnerEvent] = []
        let session = service.serve(RunnerRequest(repositories: [settings], token: FakeGitHub.token)) { events.append($0) }
        await until { !events.isEmpty }
        await #expect(throws: RunnerProblem.self) { try await add() }
        #expect(keychain.tokens.withLock { $0.isEmpty } && shown == nil)
        service.hangUp(session)

        try await add()
        events = []
        _ = service.serve(RunnerRequest(repositories: [settings], token: FakeGitHub.token)) { events.append($0) }
        await until { events.last?.ended == 1 }
        #expect(events.last?.message.contains("runner remove") == true)
        #expect(shown != nil)
    }
}
