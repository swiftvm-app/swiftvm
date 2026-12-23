import Foundation
import SwiftVMProtocol
import VMControl

/// The repositories that were added, which are served in the background.
extension RunnerService {
    /// Serves the repositories that were added before, as the daemon starts. What is wrong with one is in
    /// ``snapshot``, and keeps none of the others.
    func resume() {
        do {
            added = try RunnerSettings(directory: directory)
        } catch {
            listProblem = "SwiftVM couldn't read runners.json, so it serves no repository. Adding one starts a new list. (\(error.localizedDescription))"
        }
        for repository in added.repositories {
            // Nothing is asked with this empty token: the session is signed out until there is a real one.
            let session = open(repository, connect(repository.name, ""))
            session.isSignedOut = true
            useSavedToken(for: session)
        }
    }

    private func useSavedToken(for session: RunnerSession) {
        guard let source = session.sources.first else { return }
        let name = source.settings.name
        session.loop?.cancel()
        session.loop = Task {
            do {
                guard let token = try await keychain.read(name) else { throw RunnerProblem("There is no token for it in the keychain") }
                guard !Task.isCancelled else { return }
                source.github = connect(name, token)
            } catch {
                guard !Task.isCancelled else { return }
                session.signInProblem = "\(error.localizedDescription). \(Self.howToSignIn(to: name))"
                return
            }
            (session.isSignedOut, session.signInProblem) = (false, nil)
            await run(session)
        }
    }

    /// Serves a repository from now on, or gives the one that is added other settings.
    ///
    /// - Parameter token: Can be missing for one that is added, which then keeps the one it has.
    /// - Returns: The settings with the templates that are used.
    func add(_ repository: RunnerRepository, token: String?) async throws -> RunnerRepository {
        let name = repository.name
        try beginChange(of: name)
        defer { changing.remove(name.lowercased()) }
        let existing = session(serving: name)
        guard existing?.isAdded != false else { throw RunnerProblem("“\(name)” is served by `swiftvm runner serve`. Stop that first") }
        let settings = try await checked(repository)
        let wasAdded = added.repository(named: name) != nil
        guard token?.isEmpty == false || wasAdded else {
            throw RunnerProblem("Sign in to GitHub first: `gh auth login`, or set GH_TOKEN")
        }
        // Without a new token there is nothing to ask GitHub, and turning forks off mustn't wait for it.
        var github: RunnerGitHub?
        if let token, !token.isEmpty {
            let connection = connect(name, token)
            try await Self.checkAccess(connection)
            try await keychain.save(token, name)
            github = connection
        }
        var list = added
        list.set(settings)
        do {
            try list.save(in: directory)
        } catch {
            // Nobody would ever delete it.
            if !wasAdded { try? await keychain.save(nil, name) }
            throw error
        }
        (added, listProblem) = (list, nil)
        // One that was removed and has a job left is taken up again.
        if let session = existing.flatMap({ $0.hasEnded ? nil : $0 }), let source = session.sources.first {
            for copy in copies(of: session) where copy.stage == .preparing { copy.end(.unneeded) }
            session.isFinishing = false
            source.change(to: settings, github: github)
            for copy in copies(of: session) where copy.stage == .registered && copy.isOutdated { Task { await copy.endUnlessBusy() } }
            if github != nil {
                begin(session)
            } else if session.isSignedOut {
                useSavedToken(for: session)
            } else {
                Task { await poll(source) }
            }
        } else if let github {
            begin(open(settings, github))
        }
        try updateLogin()
        return settings
    }

    /// Serves a repository no longer. A job of it that is running finishes. Returns whether there is one.
    ///
    /// Can be called again when the token couldn't be deleted, or the start at login not changed.
    func remove(_ name: String) async throws -> Bool {
        try beginChange(of: name)
        defer { changing.remove(name.lowercased()) }
        guard added.repository(named: name) != nil else {
            let hasToken = try await keychain.read(name) != nil
            if hasToken { try await keychain.save(nil, name) }
            try updateLogin()
            guard hasToken else { throw RunnerProblem("“\(name)” isn't among the repositories that were added") }
            return isRunningJob(of: name)
        }
        var list = added
        list.remove(name)
        try list.save(in: directory)
        added = list
        if let session = session(serving: name) { finish(session) }
        let login = Result { try updateLogin() }
        do {
            try await keychain.save(nil, name)
        } catch {
            throw RunnerProblem("“\(name)” is no longer served, but its token is still in the keychain. Remove it again to delete that too. \(error.localizedDescription)")
        }
        try login.get()
        return isRunningJob(of: name)
    }

    private func isRunningJob(of name: String) -> Bool {
        session(serving: name).map { copies(of: $0).contains { $0.stage == .running } } ?? false
    }

    private func updateLogin() throws {
        do {
            try onAddedChange?()
        } catch {
            throw RunnerProblem("The change is made, but not whether SwiftVM starts when you log in: \(error.localizedDescription)")
        }
    }

    private func beginChange(of name: String) throws {
        guard changing.insert(name.lowercased()).inserted else { throw RunnerProblem("“\(name)” is just being added or removed") }
    }

    private func open(_ repository: RunnerRepository, _ github: RunnerGitHub) -> RunnerSession {
        let session = RunnerSession(isAdded: true) { _ in }
        session.sources = [RunnerSource(settings: withTemplates(repository), github: github, session: session)]
        sessions.append(session)
        return session
    }

    /// Starts to ask GitHub, or starts over with another token.
    private func begin(_ session: RunnerSession) {
        (session.isSignedOut, session.signInProblem) = (false, nil)
        session.loop?.cancel()
        session.loop = Task { await run(session) }
    }

    static func howToSignIn(to repository: String) -> String {
        "Give it a token that is still valid, in SwiftVM's settings or with `swiftvm runner add \(repository)`"
    }

    /// What the app and `swiftvm runner status` show.
    var snapshot: RunnerSnapshot {
        let served = sessions.filter(\.isAdded).flatMap { session in
            session.sources.map { source in
                let copies = copies.filter { $0.source === source }
                // A copy's own job is still in the queue until the next look.
                let queued = source.queue.filter { waiting in !copies.contains { $0.jobID == waiting.job.id } }
                return RunnerSnapshot.Repository(
                    settings: source.settings,
                    jobs: copies.map(\.summary),
                    queuedJobs: session.takesJobs ? queued.count : 0,
                    waiting: GuestFamily.allCases.compactMap { source.saidToWait[$0] },
                    problems: templateProblems(of: source.settings) + source.problems,
                    heldBack: source.heldBack,
                    isRemoved: added.repository(named: source.settings.name) == nil
                )
            }
        }
        return RunnerSnapshot(repositories: served, problem: listProblem)
    }

    private func templateProblems(of settings: RunnerRepository) -> [String] {
        guard !settings.templates.isEmpty else { return [Self.noTemplate(for: settings.name)] }
        return settings.templatesByFamily.compactMap { family, template in
            do {
                _ = try machines.checkRunnerTemplate(template, for: family)
                return nil
            } catch {
                return error.localizedDescription
            }
        }
    }
}
