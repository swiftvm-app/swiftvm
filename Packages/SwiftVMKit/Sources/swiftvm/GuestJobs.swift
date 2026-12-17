import Foundation
import GuestChannel
import SwiftVMProtocol
import VMControl

/// `swiftvm exec` and `cp`: what the guest tools do in a guest when asked from here.
///
/// The app opens the job and then only passes bytes on, so that this tool and the agent in the guest
/// speak to each other in ``JobFrame``s. Leaving asks the tools to cancel; it does not prove they stopped.
enum GuestJobs {
    /// What `swiftvm exec` exits with when it isn't the command's own status, as `timeout` and `docker`
    /// have it: the time was up, or the tool couldn't run the command or report its result.
    static let timedOutStatus: Int32 = 124
    static let failedStatus: Int32 = 125
    /// A reader that went away, as the shell reports a program that a closed pipe ended.
    static let brokenPipeStatus: Int32 = 141
    /// The most that a command run to read what it says may put out.
    static let longestCollectedOutput = 256 << 20
    /// How long such a command gets.
    static let collectTimeout: TimeInterval = 120

    // MARK: Running a job

    static func request(_ job: GuestJob, in machine: String) throws -> ControlRequest {
        let value = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(job))
        return ControlRequest(command: .job, machine: machine, job: value)
    }

    /// Has the guest tools of `machine` take on `job` and returns the connection that carries it. Stops
    /// with the reason when the app or the guest tools say no.
    static func open(_ job: GuestJob, in machine: String, failureStatus: Int32 = 1) -> Int32 {
        // A line that has gone shows as a write that fails, not as the end of this tool.
        signal(SIGPIPE, SIG_IGN)
        do {
            let (response, descriptor) = try ControlClient().openStream(request(job, in: machine))
            guard let descriptor else { fail(response.error ?? "The guest tools didn't take that on.", status: failureStatus) }
            return descriptor
        } catch {
            fail(error.localizedDescription, status: failureStatus)
        }
    }

    /// Carries a job to its end and returns how it ended.
    ///
    /// - Parameters:
    ///   - input: What a command gets as its input. Jobs that aren't commands take none.
    ///   - output: Takes what the job puts out. Returning `false` says nobody is listening any more.
    ///   - errorOutput: The same for what a command prints as errors.
    static func run(
        _ descriptor: Int32, input: Input = .none, output: (Data) -> Bool, errorOutput: (Data) -> Bool = { write($0, to: STDERR_FILENO) },
        outputFailure: () -> Never = { exit(brokenPipeStatus) }
    ) -> JobEnd {
        if input != .none {
            // Nobody else writes to the connection, so the frames of the input can't get mixed up with others.
            Thread.detachNewThread {
                if case .from(let source) = input {
                    var buffer = [UInt8](repeating: 0, count: JobFrame.maximumPayloadLength)
                    while true {
                        let count = read(source, &buffer, buffer.count)
                        if count > 0 {
                            guard JobFrame.write(.input, Data(buffer[0..<count]), to: descriptor) else { return }
                        } else if count == 0 || errno != EINTR {
                            break
                        }
                    }
                }
                // An empty frame is the end of the input.
                JobFrame.write(.input, to: descriptor)
            }
        }
        while true {
            guard let frame = try? JobFrame.read(from: descriptor) else {
                return .failure("The connection to the guest was lost before it was done.")
            }
            switch frame.kind {
            case .output:
                guard output(frame.payload) else { outputFailure() }
            case .errorOutput:
                guard errorOutput(frame.payload) else { outputFailure() }
            case .end:
                return frame.end ?? .success
            case .input:
                break
            }
        }
    }

    /// What a job is given as its input.
    enum Input: Equatable {
        /// Nothing is said about input: the job isn't a command.
        case none
        /// The command is told at once that no input is coming.
        case empty
        /// What can be read from this descriptor, to its end.
        case from(Int32)
    }

    /// Runs a job that has nothing to take in, and returns what it put out. Stops with the reason when
    /// it didn't work out.
    static func collect(_ job: GuestJob, in machine: String) -> Data {
        var collected = Data()
        let descriptor = open(job, in: machine)
        // These take a moment, not minutes. A guest that took the job on and then says nothing
        // would keep whoever asked waiting for good, and a script has nobody to press Control-C.
        let watchdog = DispatchWorkItem {
            fail("The guest tools took this on and didn't finish in \(Int(collectTimeout)) seconds.")
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + collectTimeout, execute: watchdog)
        // What comes after, a copy for one, may take as long as it takes.
        defer { watchdog.cancel() }
        let end = run(descriptor) { data in
            // A guest that sends without end isn't answering.
            guard collected.count + data.count <= longestCollectedOutput else {
                fail("The guest sent more than \(longestCollectedOutput >> 20) MB, which is no answer to this.")
            }
            collected.append(data)
            return true
        }
        if let error = end.shownError {
            fail(error)
        }
        guard end.status == 0 else { fail("The guest tools gave up, without saying why.") }
        return collected
    }

    @discardableResult
    static func write(_ data: Data, to descriptor: Int32) -> Bool {
        ByteRelay.writeAll(ArraySlice(data), to: descriptor)
    }

    // MARK: exec

    static let execUsage = "Usage: swiftvm exec <machine> [--root | --user <name>] [--cwd <folder>] [--env <name>=<value>] [--timeout <seconds>] [--result-fd <descriptor>] [--] <command> [arguments]"

    /// `swiftvm exec`: runs a command in the guest, and ends the way the command did.
    static func exec(_ arguments: [String]) -> Never {
        guard let machine = arguments.first, !machine.hasPrefix("-") else { fail(execUsage, status: failedStatus) }
        var account = Account()
        var directory: String?
        var environment: [String: String] = [:]
        var timeout: Double?
        var resultDescriptor: Int32?
        var index = 1
        func value(for option: String) -> String {
            index += 1
            guard index < arguments.count else { fail("\(option) needs a value.", status: failedStatus) }
            return arguments[index]
        }
        // Options end at the first word that isn't one, or at a double dash: what follows is the
        // command's, dashes and all.
        options: while index < arguments.count {
            let option = arguments[index]
            switch option {
            case "--":
                index += 1
                break options
            case "--root", "--user":
                account.take(option, value: option == "--user" ? value(for: option) : nil, failureStatus: failedStatus)
            case "--cwd":
                directory = value(for: option)
            case "--env":
                let pair = value(for: option).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard pair.count == 2, !pair[0].isEmpty else { fail("--env needs <name>=<value>.", status: failedStatus) }
                environment[String(pair[0])] = String(pair[1])
            case "--timeout":
                guard let seconds = Double(value(for: option)), seconds > 0, seconds.isFinite else {
                    fail("--timeout needs a number of seconds.", status: failedStatus)
                }
                timeout = seconds
            case "--result-fd":
                guard resultDescriptor == nil, let descriptor = Int32(value(for: option)), descriptor > STDERR_FILENO else {
                    fail("Give --result-fd once, with a descriptor greater than 2.", status: failedStatus)
                }
                resultDescriptor = descriptor
            default:
                guard !option.hasPrefix("-") else { fail("Unknown option \(option).\n\(execUsage)", status: failedStatus) }
                break options
            }
            index += 1
        }
        let command = Array(arguments.dropFirst(index))
        guard !command.isEmpty else { fail(execUsage, status: failedStatus) }

        let job = GuestJob.exec(.init(
            arguments: command, user: account.name, directory: directory, environment: environment.isEmpty ? nil : environment
        ))
        let completion: ExecCompletionWriter
        do {
            completion = try ExecCompletionWriter(descriptor: resultDescriptor)
        } catch {
            fail(error.localizedDescription, status: failedStatus)
        }
        signal(SIGPIPE, SIG_IGN)
        if let timeout { completion.armDeadline(timeout, machine: machine) }
        let descriptor: Int32
        let machineID: UUID?
        do {
            let client = ControlClient()
            descriptor = try ControlSocket.connect(to: client.socketURL)
            completion.connected(to: descriptor)
            let response = try client.exchange(request(job, in: machine), over: descriptor)
            guard response.ok else {
                completion.finish(ExecCompletion(machine: machine, machineID: nil, end: nil), status: failedStatus,
                                  diagnostic: response.error ?? "The guest tools didn't take that on.")
            }
            machineID = response.machines.first?.id
            completion.accepted(by: machineID)
        } catch {
            completion.finish(ExecCompletion(machine: machine, machineID: nil, end: nil), status: failedStatus, diagnostic: error.localizedDescription)
        }
        // What is typed at a terminal isn't the command's to read: it has no terminal of its own.
        let end = run(descriptor, input: isatty(STDIN_FILENO) == 1 ? .empty : .from(STDIN_FILENO), output: { write($0, to: STDOUT_FILENO) }, outputFailure: {
            completion.finish(ExecCompletion(machine: machine, machineID: machineID, end: nil), status: brokenPipeStatus)
        })
        completion.finish(ExecCompletion(machine: machine, machineID: machineID, end: end),
                          status: end.status ?? end.signal.flatMap { (1...127).contains($0) ? 128 + $0 : nil } ?? failedStatus, diagnostic: end.shownError)
    }

    /// The account a command runs as, the way `--root` and `--user` name it.
    struct Account {
        /// `nil` leaves it to the app: the machine's own account.
        var name: String?

        mutating func take(_ option: String, value: String?, failureStatus: Int32 = 1) {
            guard name == nil else { fail("Give --root or --user, once.", status: failureStatus) }
            name = option == "--root" ? "root" : value
        }
    }

    // MARK: cp

    static let copyUsage = "Usage: swiftvm cp [--root | --user <name>] <from> <to>, where one of the two is <machine>:<path>"

    /// Puts what arrives on its input where `cp -R` would: into `$1` if that is a folder, under the name
    /// `$1` otherwise. `$2` is the name it arrives under, a dot for the contents of a folder.
    private static let unpackScript = """
        set -e
        dest=$1
        name=$2
        if [ "$name" = . ]; then
            mkdir -p -- "$dest"
            exec tar --no-same-owner -xf - -C "$dest"
        fi
        if [ -d "$dest" ]; then
            exec tar --no-same-owner -xf - -C "$dest"
        fi
        parent=$(dirname -- "$dest")
        [ -d "$parent" ] || { echo "$parent: no such folder" >&2; exit 1; }
        work=$(mktemp -d "$parent/.swiftvm-cp.XXXXXX")
        trap 'rm -rf -- "$work"' EXIT
        tar --no-same-owner -xf - -C "$work"
        mv -f -- "$work/$name" "$dest"
        """

    private static let packScript = """
        cd -- "$(dirname -- "$1")" && exec tar -cf - -- "$(basename -- "$1")"
        """

    /// `swiftvm cp`: copies a file or a folder into a guest or out of one, as a tar archive that a
    /// command in the guest unpacks or packs.
    static func copy(_ arguments: [String]) -> Never {
        var account = Account()
        var places: [String] = []
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--root":
                account.take(argument, value: nil)
            case "--user":
                index += 1
                guard index < arguments.count else { fail("--user needs a value.") }
                account.take(argument, value: arguments[index])
            default:
                guard !argument.hasPrefix("--") else { fail("Unknown option \(argument).\n\(copyUsage)") }
                places.append(argument)
            }
            index += 1
        }
        guard places.count == 2 else { fail(copyUsage) }
        switch (CopyEndpoint(places[0]), CopyEndpoint(places[1])) {
        case (.local(let source), .guest(let machine, let destination)):
            if isWindows(machine) {
                copyIntoWindows(source, to: destination, in: machine, as: account.name)
            }
            copyIn(source, to: destination, in: machine, as: account.name)
        case (.guest(let machine, let source), .local(let destination)):
            if isWindows(machine) {
                copyOutOfWindows(source, in: machine, to: destination, as: account.name)
            }
            copyOut(source, in: machine, to: destination, as: account.name)
        case (.local, .local):
            fail("Neither is in a virtual machine. \(copyUsage)")
        case (.guest, .guest):
            fail("Copying from one virtual machine to another isn't done in one step: copy to this Mac first.")
        }
    }

    // MARK: cp in Windows

    /// Whether `machine` runs Windows, which has `tar` but no shell to say where it unpacks.
    private static func isWindows(_ machine: String) -> Bool {
        send(ControlRequest(command: .info, machine: machine)).machines.first?.family == "windows"
    }

    /// What a path in a Windows guest is, as PowerShell there says: whether it is a folder, and where
    /// what would be put there goes. Only text comes back, which PowerShell passes on intact; the
    /// archive itself goes straight to `tar`, which PowerShell would turn into text.
    private struct WindowsPlace {
        var isFolder: Bool
        /// The whole path, with `~` and a relative path resolved.
        var full: String
        /// Empty for the root of a drive.
        var parent: String
        var leaf: String
    }

    private static func windowsPlace(of path: String, creatingFolder: Bool, in machine: String, as user: String?) -> WindowsPlace {
        // The path comes in the environment: in the script PowerShell would read quotes of several
        // kinds in it, also the curly ones a Mac types.
        // Without a console to draw it on, PowerShell writes the progress of loading its modules to
        // errors, as XML, and what it prints in the code page of DOS.
        let script = """
            $ProgressPreference = 'SilentlyContinue'
            [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false
            $p = $env:SWIFTVM_PLACE
            if ($\(creatingFolder ? "true" : "false")) { New-Item -ItemType Directory -Force -Path $p | Out-Null }
            $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($p)
            if (Test-Path -LiteralPath $full -PathType Container) { 'folder' } elseif (Test-Path -LiteralPath $full) { 'file' } else { 'none' }
            $full
            Split-Path -Parent $full
            Split-Path -Leaf $full
            """
        // As UTF-16 in Base64: nothing in it is read by a shell on its way.
        var encoded = Data()
        for unit in script.utf16 {
            encoded.append(UInt8(unit & 0xFF))
            encoded.append(UInt8(unit >> 8))
        }
        let job = GuestJob.exec(.init(
            arguments: ["powershell.exe", "-NoProfile", "-NonInteractive", "-EncodedCommand", encoded.base64EncodedString()], user: user,
            environment: ["SWIFTVM_PLACE": path]
        ))
        // Every line counts, also the empty one that is the parent of a drive's root.
        let lines = String(decoding: collect(job, in: machine), as: UTF8.self)
            .replacingOccurrences(of: "\r", with: "").split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.count >= 4, !lines[1].isEmpty else { fail("“\(path)” isn't a place in “\(machine)”.") }
        return WindowsPlace(isFolder: lines[0] == "folder", full: lines[1], parent: lines[2], leaf: lines[3])
    }

    /// `text` as a pattern for the `-s` of this Mac's tar, which reads basic regular expressions: only
    /// what is special in those is escaped.
    static func tarPattern(_ text: String) -> String {
        var pattern = ""
        for character in text {
            if "\\.[]*^$".contains(character) { pattern.append("\\") }
            pattern.append(character)
        }
        return pattern
    }

    /// `text` as what `-s` puts in place of a match, where `~` stands for the match.
    static func tarReplacement(_ text: String) -> String {
        var replacement = ""
        for character in text {
            if "\\~".contains(character) { replacement.append("\\") }
            replacement.append(character)
        }
        return replacement
    }

    private static func copyIntoWindows(_ source: String, to destination: String, in machine: String, as user: String?) -> Never {
        guard !destination.isEmpty else { fail("Missing where to put it in “\(machine)”.") }
        let isContents = source == "." || source.hasSuffix("/.")
        let url = URL(fileURLWithPath: source).standardizedFileURL
        var information = stat()
        guard lstat(url.path, &information) == 0 else { fail("“\(source)” isn't there.") }
        let (parent, name) = isContents ? (url.path, ".") : (url.deletingLastPathComponent().path, url.lastPathComponent)
        let place = windowsPlace(of: destination, creatingFolder: isContents, in: machine, as: user)

        // Into a folder that is there it goes under its own name; anywhere else under the name given.
        var arguments = ["--no-xattrs", "--no-mac-metadata", "-cf", "-", "-C", parent]
        let folder: String
        if place.isFolder {
            folder = place.full
        } else {
            guard !place.parent.isEmpty else { fail("“\(destination)” isn't a place for a file in “\(machine)”.") }
            folder = place.parent
            // `/` is in no name, on this Mac or in Windows.
            arguments += ["-s", "/^\(tarPattern(name))/\(tarReplacement(place.leaf))/"]
        }
        arguments += ["--", name]
        let archive = Pipe()
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = arguments
        tar.environment = ProcessInfo.processInfo.environment.merging(archiveEnvironment) { _, new in new }
        tar.standardInput = FileHandle.nullDevice
        tar.standardOutput = archive
        let job = GuestJob.exec(.init(arguments: ["tar.exe", "-xf", "-", "-C", folder], user: user))
        let descriptor = open(job, in: machine)
        do {
            try tar.run()
        } catch {
            fail("tar couldn't be run: \(error.localizedDescription)")
        }
        let packed = archive.fileHandleForReading.fileDescriptor
        let end = run(descriptor, input: .from(packed)) { _ in true }
        if end.error != nil || end.status != 0 {
            tar.terminate()
        } else {
            var rest = [UInt8](repeating: 0, count: 64 * 1024)
            while read(packed, &rest, rest.count) > 0 {}
        }
        tar.waitUntilExit()
        finishCopy(end, archiver: tar)
    }

    private static func copyOutOfWindows(_ source: String, in machine: String, to destination: String, as user: String?) -> Never {
        guard !source.isEmpty else { fail("Missing what to copy from “\(machine)”.") }
        let isContents = source == "." || source.hasSuffix("/.") || source.hasSuffix("\\.")
        let folderPath = source == "." ? "." : String(source.dropLast(2))
        let place = windowsPlace(of: isContents ? folderPath : source, creatingFolder: false, in: machine, as: user)
        guard place.isFolder || !isContents else { fail("“\(source)” isn't a folder in “\(machine)”.") }
        // The whole of a drive is its contents.
        guard isContents || !place.parent.isEmpty else { fail("To copy all of “\(source)”, copy “\(source).”: what is in it.") }
        // `tar` itself, with no shell around it, so that the archive reaches this Mac as it is.
        let folder = isContents ? place.full : place.parent
        let name = isContents ? "." : place.leaf
        copyOut(name, in: machine, to: destination, as: user, packing: ["tar.exe", "-cf", "-", "-C", folder, "--", name])
    }

    /// What the commands that pack and unpack in the guest run with: macOS keeps its tar from adding
    /// files of its own with this, and Linux doesn't mind.
    private static let archiveEnvironment = ["COPYFILE_DISABLE": "1"]

    private static func copyIn(_ source: String, to destination: String, in machine: String, as user: String?) -> Never {
        guard !destination.isEmpty else { fail("Missing where to put it in “\(machine)”.") }
        // `folder/.` is the folder's contents, as it is to cp.
        let isContents = source == "." || source.hasSuffix("/.")
        let url = URL(fileURLWithPath: source).standardizedFileURL
        // The link itself is copied, even when its target isn't on this Mac.
        var information = stat()
        guard lstat(url.path, &information) == 0 else { fail("“\(source)” isn't there.") }
        let (parent, name) = isContents ? (url.path, ".") : (url.deletingLastPathComponent().path, url.lastPathComponent)

        let archive = Pipe()
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["--no-xattrs", "--no-mac-metadata", "-cf", "-", "-C", parent, "--", name]
        tar.environment = ProcessInfo.processInfo.environment.merging(archiveEnvironment) { _, new in new }
        tar.standardInput = FileHandle.nullDevice
        tar.standardOutput = archive
        let job = GuestJob.exec(.init(
            arguments: ["/bin/sh", "-c", unpackScript, "swiftvm-cp", destination, name], user: user, environment: archiveEnvironment
        ))
        let descriptor = open(job, in: machine)
        do {
            try tar.run()
        } catch {
            fail("tar couldn't be run: \(error.localizedDescription)")
        }
        // The pipe's other end is tar's alone once tar runs, so that tar's end is the end of the archive.
        let packed = archive.fileHandleForReading.fileDescriptor
        let end = run(descriptor, input: .from(packed)) { _ in true }
        if end.error != nil || end.status != 0 {
            // The guest's side gave up before the archive was through, and nobody takes the rest of
            // it. tar would wait for someone to, for good.
            tar.terminate()
        } else {
            // The guest has all it needs. What tar still has to say after that is read to its end.
            var rest = [UInt8](repeating: 0, count: 64 * 1024)
            while read(packed, &rest, rest.count) > 0 {}
        }
        tar.waitUntilExit()
        finishCopy(end, archiver: tar)
    }

    /// - Parameter packing: The command that packs `source` in the guest, where that isn't the shell's.
    private static func copyOut(
        _ source: String, in machine: String, to destination: String, as user: String?, packing: [String]? = nil
    ) -> Never {
        guard !source.isEmpty else { fail("Missing what to copy from “\(machine)”.") }
        let isContents = source == "." || source.hasSuffix("/.")
        // The last part of a path in the guest, read as text: this Mac's folders have no say in it.
        let name = isContents ? "." : String(source.split(separator: "/").last ?? "")
        guard !name.isEmpty, name != "..", isContents || name != "." else {
            fail("“\(source)” doesn't name a file or a folder in “\(machine)”. To copy what is in a folder, end its path with a slash and a dot, as in \(machine):/srv/.")
        }
        let target = URL(fileURLWithPath: destination).standardizedFileURL
        var isFolder: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: target.path, isDirectory: &isFolder)
        // The archive is the guest's word. It is unpacked in a folder of its own, next to where the copy
        // goes, and only what was asked for is taken out of it.
        let home = isContents || (exists && isFolder.boolValue) ? target : target.deletingLastPathComponent()
        let work: URL
        do {
            if isContents {
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            }
            work = home.appending(path: ".swiftvm-cp.\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        } catch {
            fail(error.localizedDescription)
        }
        func leave(_ message: String) -> Never {
            try? FileManager.default.removeItem(at: work)
            fail(message)
        }

        let archive = Pipe()
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-xf", "-", "-C", work.path]
        tar.standardInput = archive
        tar.standardOutput = FileHandle.nullDevice
        let job = GuestJob.exec(.init(
            arguments: packing ?? ["/bin/sh", "-c", packScript, "swiftvm-cp", source], user: user, environment: archiveEnvironment
        ))
        let descriptor = open(job, in: machine)
        do {
            try tar.run()
        } catch {
            leave("tar couldn't be run: \(error.localizedDescription)")
        }
        let packed = archive.fileHandleForWriting.fileDescriptor
        // A tar that gave up shows in how it exits. The guest's side is heard out either way.
        let end = run(descriptor, input: .empty) { data in
            write(data, to: packed)
            return true
        }
        try? archive.fileHandleForWriting.close()
        tar.waitUntilExit()
        guard end.error == nil, end.status == 0, tar.terminationStatus == 0 else {
            try? FileManager.default.removeItem(at: work)
            finishCopy(end, archiver: tar)
        }

        // cp puts it where cp would: into a folder that is there, under the name given otherwise.
        let unpacked = isContents ? work.path + "/." : work.appending(path: name).path
        var information = stat()
        guard isContents || lstat(unpacked, &information) == 0 else { leave("The guest sent something else than what was asked for.") }
        let cp = Process()
        cp.executableURL = URL(fileURLWithPath: "/bin/cp")
        cp.arguments = ["-Rc", unpacked, target.path]
        do {
            try cp.run()
        } catch {
            leave("cp couldn't be run: \(error.localizedDescription)")
        }
        cp.waitUntilExit()
        try? FileManager.default.removeItem(at: work)
        exit(cp.terminationStatus)
    }

    /// Ends `swiftvm cp` the way its two halves ended.
    private static func finishCopy(_ end: JobEnd, archiver: Process) -> Never {
        if let error = end.shownError {
            fail(error)
        }
        guard end.status == 0 else { exit(end.status ?? 1) }
        exit(archiver.terminationStatus)
    }
}
