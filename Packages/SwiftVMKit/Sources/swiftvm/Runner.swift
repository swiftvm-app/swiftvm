import Foundation
import GuestChannel
import SwiftVMProtocol
import VMControl

/// `swiftvm runner`: has the daemon run the GitHub Actions jobs of repositories, for as long as `serve`
/// runs, or in the background for those that are added.
enum Runner {
    struct ParseError: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    enum Call: Equatable {
        case serve([RunnerRepository])
        case add(RunnerRepository)
        case remove(String)
        case status
        case image(RunnerImageRequest)
    }

    static let usage = """
        Usage: swiftvm runner serve <owner/repo>... [--linux|--macos|--windows <template>] [--allow-forks] [--workflow <file>]
               swiftvm runner add <owner/repo> [the same options]
               swiftvm runner remove <owner/repo>
               swiftvm runner status
               swiftvm runner image linux|macos|windows [--replace] [--xcode <Xcode.app>] [--build-tools]
        """

    static func run(_ arguments: [String]) {
        do {
            switch try parse(arguments) {
            case .serve(let repositories):
                let runner = RunnerRequest(repositories: repositories, token: token())
                let (response, connection) = try client(offering: .serveRunners).openStream(.init(command: .serveRunners, runner: runner))
                guard let connection else { fail(response.error ?? "The command failed.") }
                let interrupts = stopOnInterrupt(connection)
                try withExtendedLifetime(interrupts) { try show(from: connection) }
            case .add(let repository):
                try change(.addRunner, RunnerRequest(repositories: [repository], token: token()))
            case .remove(let name):
                try change(.removeRunner, RunnerRequest(repositories: [RunnerRepository(name: name, templates: [:])]))
            case .status:
                try showStatus()
            case .image(let image):
                let request = RunnerRequest(repositories: [], image: image)
                let response = try client(offering: .makeRunnerImage).send(ControlRequest(command: .makeRunnerImage, runner: request))
                guard response.ok else { fail(response.error ?? "The command failed.") }
                try follow(image)
            }
        } catch {
            fail(error.localizedDescription)
        }
    }

    private static func client(offering command: ControlRequest.Command) throws -> ControlClient {
        let client = ControlClient.commandLine
        guard try client.send(.hello(name: "swiftvm")).hello?.offers(command.rawValue) == true else { fail(tooOld) }
        return client
    }

    private static let tooOld = "The SwiftVM that is running is older than this tool. Quit it with `swiftvm quit` and try again."

    private static func change(_ command: ControlRequest.Command, _ request: RunnerRequest) throws {
        let response = try client(offering: command).send(ControlRequest(command: command, runner: request))
        guard response.ok else { fail(response.error ?? "The command failed.") }
        if let note = response.note { print(ShownText.line(note, limit: 500)) }
    }

    static func parse(_ arguments: [String]) throws -> Call {
        var options = arguments.makeIterator()
        guard let command = options.next(), ["serve", "add", "remove", "status", "image"].contains(command) else { throw ParseError(message: usage) }
        if command == "image" { return .image(try image(Array(arguments.dropFirst()))) }
        let takesOptions = command == "serve" || command == "add"
        var names: [String] = []
        var settings = RunnerRepository(name: "", templates: [:])
        while let argument = options.next() {
            func value() throws -> String {
                guard let value = options.next(), !value.isEmpty, !value.hasPrefix("--") else { throw ParseError(message: "\(argument) needs a value. \(usage)") }
                return value
            }
            switch argument {
            case "--linux" where takesOptions, "--macos" where takesOptions, "--windows" where takesOptions:
                let family = GuestFamily.allCases.first { "--\($0.rawValue.lowercased())" == argument }!
                guard settings.templates.updateValue(try value(), forKey: family.rawValue) == nil else {
                    throw ParseError(message: "\(argument) can be given once: each system has one template.")
                }
            case "--allow-forks" where takesOptions:
                settings.allowsForks = true
            case "--workflow" where takesOptions:
                let file = try value()
                guard let path = RunnerRepository.workflowPath(file) else {
                    throw ParseError(message: "“\(file)” isn't a workflow file. Name one from .github/workflows, such as ci.yml.")
                }
                settings.workflows.append(path)
            case let name where !name.hasPrefix("-"):
                guard RunnerRepository.isValidName(name) else {
                    throw ParseError(message: "“\(name)” isn't a repository. Name one as owner/repo.")
                }
                guard !names.contains(where: { $0.lowercased() == name.lowercased() }) else {
                    throw ParseError(message: "“\(name)” is named twice.")
                }
                names.append(name)
            default:
                throw ParseError(message: "Unknown option \(argument). \(usage)")
            }
        }
        let repositories = names.map { name in
            var repository = settings
            repository.name = name
            return repository
        }
        switch command {
        case "serve" where !names.isEmpty: return .serve(repositories)
        case "add" where names.count == 1: return .add(repositories[0])
        case "remove" where names.count == 1: return .remove(names[0])
        case "status" where names.isEmpty: return .status
        default: throw ParseError(message: usage)
        }
    }

    private static func image(_ arguments: [String]) throws -> RunnerImageRequest {
        var systems: [GuestFamily] = []
        var replaces: Bool?
        var xcode: String?
        var includesBuildTools: Bool?
        var arguments = arguments.makeIterator()
        while let argument = arguments.next() {
            if argument == "--replace" {
                replaces = true
            } else if argument == "--build-tools" {
                includesBuildTools = true
            } else if argument == "--xcode" {
                guard let path = arguments.next(), !path.isEmpty, !path.hasPrefix("--") else { throw ParseError(message: "--xcode needs the path of an Xcode app. \(usage)") }
                xcode = URL(fileURLWithPath: path).path
            } else if let family = GuestFamily.allCases.first(where: { $0.rawValue.lowercased() == argument }) {
                systems.append(family)
            } else {
                throw ParseError(message: "Unknown \(argument.hasPrefix("-") ? "option" : "system") \(argument). \(usage)")
            }
        }
        guard systems.count == 1, xcode == nil || systems == [.macOS], includesBuildTools == nil || systems == [.windows] else { throw ParseError(message: usage) }
        return RunnerImageRequest(system: systems[0].rawValue, replaces: replaces, xcodePath: xcode, includesBuildTools: includesBuildTools)
    }

    // MARK: Images

    /// Shows how the build goes until it is over. It is the daemon's, so ending this tool doesn't end it.
    private static func follow(_ request: RunnerImageRequest) throws {
        let (response, connection) = try ControlClient.commandLine.openStream(ControlRequest(command: .subscribe))
        guard let connection else { fail(response.error ?? "The command failed.") }
        let template = "runner-\(request.system.lowercased())"
        var machine: String?
        /// The template that had the name when the build began.
        var replaced: UUID?
        var step = ""
        var said = ""
        func say(_ text: String) throws {
            guard text != said else { return }
            said = text
            try ControlSocket.writeLine(Data("\(time.string(from: Date()))  \(ShownText.line(text, limit: 500))".utf8), to: STDOUT_FILENO)
        }
        func show(_ host: HostSnapshot) throws {
            let saved = host.templates.first { $0.template.name.lowercased() == template }?.template.id
            guard let image = host.runners?.images.first(where: { $0.system == request.system }) else {
                // A build that failed is no longer shown once its machine is deleted, which may be before this looks.
                guard machine != nil, let saved, saved != replaced else { fail("The template “\(template)” wasn't built.") }
                try say("The template “\(template)” is ready")
                exit(0)
            }
            if let problem = image.problem { fail(ShownText.line(problem, limit: 1000)) }
            if machine == nil {
                try say("Building “\(template)” in the machine “\(image.machine)”. Ctrl-C leaves it running, and deleting the machine calls it off")
            }
            if machine == nil { replaced = saved }
            machine = image.machine
            // The rest of the host's state changes meanwhile.
            guard image.step != step else { return }
            step = image.step
            try say(step)
        }
        func show(_ creation: CreationSnapshot) throws {
            guard creation.name == machine, creation.errorMessage == nil else { return }
            // In steps of ten, to be a few lines and not a hundred.
            try say(creation.status + (creation.fraction.map { " \(Int($0 * 10) * 10)%" } ?? ""))
        }
        while let line = ControlSocket.readLine(from: connection) {
            switch try StateEvent.read(line) {
            case .snapshot(let snapshot):
                try show(snapshot.host)
                try snapshot.creations.forEach(show)
            case .host(let host): try show(host)
            case .creation(let creation): try show(creation)
            default: break
            }
        }
        fail("SwiftVM stopped.")
    }

    private static let time: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    // MARK: Status

    private static func showStatus() throws {
        let (response, connection) = try ControlClient.commandLine.openStream(ControlRequest(command: .subscribe))
        guard let connection else { fail(response.error ?? "The command failed.") }
        defer { close(connection) }
        // The first event has everything as it is now.
        guard let line = ControlSocket.readLine(from: connection), case .snapshot(let snapshot)? = try StateEvent.read(line) else {
            fail("SwiftVM stopped.")
        }
        guard let runners = snapshot.host.runners else { fail(tooOld) }
        // Names of jobs and templates are other people's.
        for line in lines(of: runners) { print(ShownText.line(line, limit: 1000)) }
    }

    private static func lines(of runners: RunnerSnapshot) -> [String] {
        let images = runners.images.map { "The image runner-\($0.system.lowercased()): \($0.problem ?? $0.step)" }
        if let problem = runners.problem { return [problem] + images }
        guard !runners.repositories.isEmpty else { return ["No repository is served in the background. Add one with `swiftvm runner add <owner/repo>`."] + images }
        return images + runners.repositories.flatMap { repository in
            let labels = repository.settings.labels.joined(separator: ", ")
            let state = repository.isRemoved ? "removed, finishes its last job" : !repository.jobs.isEmpty ? "at work" : "waiting for jobs"
            var lines = ["\(repository.settings.name): \(state)\(labels.isEmpty ? "" : " (\(labels))")"]
            lines += repository.jobs.map { "  \($0.name): \($0.isRunning ? "running in" : "starting") \($0.copy)" }
            lines += repository.waiting.map { "  \($0)" }
            if repository.queuedJobs > 0 { lines.append("  \(repository.queuedJobs == 1 ? "One job waits" : "\(repository.queuedJobs) jobs wait") for a copy") }
            lines += repository.problems.map { "  Problem: \($0)" }
            if let held = repository.heldBack {
                lines.append("  Last job held back, \(held.date.formatted(date: .abbreviated, time: .shortened)): \(held.job), because \(held.reason). \(held.option) lets such jobs run")
            }
            return lines
        }
    }

    // MARK: Serving

    /// What to sign in to GitHub with. It goes to the daemon in the request, and nowhere else.
    private static func token() -> String {
        if let token = ProcessInfo.processInfo.environment["GH_TOKEN"], !token.isEmpty { return token }
        let gh = Process()
        let output = Pipe()
        gh.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        gh.arguments = ["gh", "auth", "token", "--hostname", "github.com"]
        gh.standardInput = FileHandle.nullDevice
        gh.standardOutput = output
        gh.standardError = FileHandle.nullDevice
        guard (try? gh.run()) != nil else { failSignIn() }
        let said = (try? output.fileHandleForReading.readToEnd()) ?? Data()
        gh.waitUntilExit()
        let token = String(decoding: said, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard gh.terminationStatus == 0, !token.isEmpty else { failSignIn() }
        return token
    }

    private static func failSignIn() -> Never {
        fail("Sign in to GitHub first: run `gh auth login`, or set GH_TOKEN to a token that can administer the repository.")
    }

    /// The first Ctrl-C lets the jobs that run finish. The second ends this tool, and the jobs with it.
    private static func stopOnInterrupt(_ connection: Int32) -> any DispatchSourceSignal {
        signal(SIGINT, SIG_IGN)
        _ = fcntl(connection, F_SETNOSIGPIPE, 1)
        let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: DispatchQueue(label: "SwiftVM runner interrupts"))
        nonisolated(unsafe) var isFinishing = false // Only used on that queue.
        source.setEventHandler {
            if isFinishing { exit(130) }
            isFinishing = true
            if let line = try? JSONEncoder().encode(RunnerInstruction(finish: true)) { try? ControlSocket.writeLine(line, to: connection) }
        }
        source.resume()
        return source
    }

    private static func show(from connection: Int32) throws {
        var isFirst = true
        while let line = ControlSocket.readLine(from: connection) {
            guard let event = try? JSONDecoder().decode(RunnerEvent.self, from: line) else { continue }
            // Whoever writes a workflow names its jobs.
            let message = ShownText.line(event.message, limit: 500)
            if let status = event.ended, status != 0 { fail(message, status: status) }
            let hint = isFirst ? ". Press Ctrl-C to stop" : ""
            isFirst = false
            try ControlSocket.writeLine(Data("\(time.string(from: event.date))  \(message)\(hint)".utf8), to: STDOUT_FILENO)
            if event.ended != nil { exit(0) }
        }
        fail("SwiftVM stopped.")
    }
}
