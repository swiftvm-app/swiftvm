import Foundation
import GuestChannel
import SwiftVMProtocol
import VMControl

/// `swiftvm runner serve`: has the daemon run the GitHub Actions jobs of repositories, for as long as this runs.
enum Runner {
    struct ParseError: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static let usage = "Usage: swiftvm runner serve <owner/repo>... --linux|--macos|--windows <template> [--allow-forks] [--workflow <file>]"

    static func run(_ arguments: [String]) {
        do {
            let repositories = try parse(arguments)
            guard let token = token() else {
                fail("Sign in to GitHub first: run `gh auth login`, or set GH_TOKEN to a token that can administer the repository.")
            }
            let client = ControlClient.commandLine
            guard try client.send(.hello(name: "swiftvm")).hello?.offers(ControlRequest.Command.serveRunners.rawValue) == true else {
                fail("The SwiftVM that is running is older than this tool. Quit it with `swiftvm quit` and try again.")
            }
            let request = ControlRequest(command: .serveRunners, runner: RunnerRequest(repositories: repositories, token: token))
            let (response, connection) = try client.openStream(request)
            guard let connection else { fail(response.error ?? "The command failed.") }
            let interrupts = stopOnInterrupt(connection)
            try withExtendedLifetime(interrupts) { try show(from: connection) }
        } catch {
            fail(error.localizedDescription)
        }
    }

    static func parse(_ arguments: [String]) throws -> [RunnerRepository] {
        var options = arguments.makeIterator()
        guard options.next() == "serve" else { throw ParseError(message: usage) }
        var names: [String] = []
        var settings = RunnerRepository(name: "", templates: [:])
        while let argument = options.next() {
            func value() throws -> String {
                guard let value = options.next(), !value.isEmpty, !value.hasPrefix("--") else { throw ParseError(message: "\(argument) needs a value. \(usage)") }
                return value
            }
            switch argument {
            case "--linux", "--macos", "--windows":
                let family = GuestFamily.allCases.first { "--\($0.rawValue.lowercased())" == argument }!
                guard settings.templates.updateValue(try value(), forKey: family.rawValue) == nil else {
                    throw ParseError(message: "\(argument) can be given once: each system has one template.")
                }
            case "--allow-forks":
                settings.allowsForks = true
            case "--workflow":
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
        guard !names.isEmpty, !settings.templates.isEmpty else { throw ParseError(message: usage) }
        return names.map { name in
            var repository = settings
            repository.name = name
            return repository
        }
    }

    /// What to sign in to GitHub with. It goes to the daemon in the request, and nowhere else.
    private static func token() -> String? {
        if let token = ProcessInfo.processInfo.environment["GH_TOKEN"], !token.isEmpty { return token }
        let gh = Process()
        let output = Pipe()
        gh.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        gh.arguments = ["gh", "auth", "token", "--hostname", "github.com"]
        gh.standardInput = FileHandle.nullDevice
        gh.standardOutput = output
        gh.standardError = FileHandle.nullDevice
        guard (try? gh.run()) != nil else { return nil }
        let said = (try? output.fileHandleForReading.readToEnd()) ?? Data()
        gh.waitUntilExit()
        let token = String(decoding: said, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return gh.terminationStatus == 0 && !token.isEmpty ? token : nil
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
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        var isFirst = true
        while let line = ControlSocket.readLine(from: connection) {
            guard let event = try? JSONDecoder().decode(RunnerEvent.self, from: line) else { continue }
            // Whoever writes a workflow names its jobs.
            let message = ShownText.line(event.message, limit: 500)
            if let status = event.ended, status != 0 { fail(message, status: status) }
            let hint = isFirst ? ". Press Ctrl-C to stop" : ""
            isFirst = false
            try ControlSocket.writeLine(Data("\(formatter.string(from: event.date))  \(message)\(hint)".utf8), to: STDOUT_FILENO)
            if event.ended != nil { exit(0) }
        }
        fail("SwiftVM stopped.")
    }
}
