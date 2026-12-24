import Foundation
import GuestChannel
import Synchronization
import SwiftVMProtocol

extension VirtualMachine {
    /// Copies files and folders from this Mac into a folder in the guest, under their own names, as `cp -R`
    /// would. The folder is in the home folder of whoever is logged in at the guest's screen, and has to be
    /// there already. The files go as archives that this Mac's `tar` packs and the guest's unpacks, as
    /// `swiftvm cp` sends them. Calling it off stops the copy where it is.
    func copyIntoGuest(_ files: [URL], folder: String, onProgress: (@Sendable (UInt64) -> Void)? = nil) async throws {
        func send(_ files: [URL], to unpack: [String], onProgress: (@Sendable (UInt64) -> Void)? = nil) async throws {
            try await GuestFileCopy.send(files, over: openJob(.exec(.init(arguments: unpack))), onProgress: onProgress)
        }
        let unpack = ["/bin/sh", "-c", #"exec tar --no-same-owner -xf - -C "$1""#, "swiftvm-drop", folder]
        switch configuration.os.family {
        case .windows:
            // Windows has tar, but no shell that would leave the archive as it is.
            try await send(files, to: ["tar.exe", "-xf", "-", "-C", folder], onProgress: onProgress)
        case .linux:
            try await send(files, to: unpack, onProgress: onProgress)
        case .macOS:
            // Finder knows a file by the file itself, not its name, from when a drag first comes over it. Tar
            // would put a new file in place of the empty one a drop begins with, and leave Finder holding one
            // that is gone: a file is written into the one that is there instead. Tar unpacks a folder into
            // the one that is there.
            let totals = GuestFileCopy.ByteTotals()
            let report: (@Sendable (UInt64) -> Void)? = onProgress.map { callback in
                { @Sendable bytes in
                    let total = totals.state.withLock { state -> UInt64 in
                        state.current = bytes
                        return state.completed + bytes
                    }
                    callback(total)
                }
            }
            for file in files {
                let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
                guard attributes[.type] as? FileAttributeType == .typeRegular,
                      let mode = attributes[.posixPermissions] as? Int,
                      let modified = attributes[.modificationDate] as? Date
                else {
                    try await send([file], to: unpack, onProgress: report)
                    totals.state.withLock { $0.completed += $0.current; $0.current = 0 }
                    continue
                }
                try await send([file], to: [
                    "/bin/sh", "-c", #"tar -xOf - > "$1" && chmod "$2" "$1" && touch -m -d "$3" "$1""#, "swiftvm-drop",
                    folder + "/" + GuestFileCopy.name(of: file), String(mode & 0o777, radix: 8), modified.ISO8601Format(),
                ], onProgress: report)
                totals.state.withLock { $0.completed += $0.current; $0.current = 0 }
            }
        }
    }

    /// Sends files from this Mac, under their own names, as a tar archive to the input of a command in the
    /// guest, and returns once the command has ended. Calling it off stops both.
    public func send(_ files: [URL], to command: GuestJob.Exec) async throws {
        try await GuestFileCopy.send(files, over: openJob(.exec(command)))
    }

    /// Copies files and folders from this Mac into the guest for its clipboard, under their own names: into
    /// the folder of the copy, named `copy` under ``GuestClipboardFolder`` in the home folder of whoever is
    /// logged in at the guest's screen. The names in the archive begin with that folder, which unpacking it
    /// makes. Calling it off stops the copy where it is.
    func copyIntoGuestClipboard(_ files: [URL], copy: String) async throws {
        let unpack = ["/bin/sh", "-c", "exec tar --no-same-owner -xf -"]
        let (folder, command) = switch configuration.os.family {
        case .macOS: (GuestClipboardFolder.macOS, unpack)
        case .linux: (GuestClipboardFolder.linux, unpack)
        // An archive's names have slashes, whatever the system.
        case .windows: (GuestClipboardFolder.windows.replacingOccurrences(of: #"\"#, with: "/"), ["tar.exe", "-xf", "-"])
        }
        try await GuestFileCopy.send(files, under: folder + "/" + copy, over: openJob(.exec(.init(arguments: command))))
    }

    /// Copies the files and folders at `paths` in the guest into `folder` on this Mac, under their own
    /// names, and returns where each is. The guest's `tar` packs them, and gives up once the archive is
    /// longer than `limit` bytes. Calling it off stops the copy where it is.
    func copyOutOfGuest(_ paths: [String], into folder: URL, limit: Int, onProgress: (@Sendable (UInt64) -> Void)? = nil) async throws -> [URL] {
        let family = configuration.os.family
        var names: [String] = []
        var taken = Set<String>()
        var arguments: [String] = []
        for path in paths {
            // Two names that this Mac's file systems take for one would land in one place.
            guard let place = GuestFileCopy.place(of: path, on: family),
                  taken.insert(place.name.folding(options: .caseInsensitive, locale: nil)).inserted
            else {
                throw GuestJobError.refused("The guest named files that can't be copied to this Mac together.")
            }
            names.append(place.name)
            // `./` keeps a name that begins with a dash from reading as an option.
            arguments += ["-C", place.folder, "./" + place.name]
        }
        let pack: GuestJob.Exec = switch family {
        // macOS keeps its tar from adding files of its own with these.
        case .macOS:
            .init(
                arguments: ["/bin/sh", "-c", #"exec tar --no-xattrs --no-mac-metadata -cf - "$@""#, "swiftvm-clipboard"] + arguments,
                environment: ["COPYFILE_DISABLE": "1"]
            )
        case .linux: .init(arguments: ["/bin/sh", "-c", #"exec tar -cf - "$@""#, "swiftvm-clipboard"] + arguments)
        case .windows: .init(arguments: ["tar.exe", "-cf", "-"] + arguments)
        }
        try await GuestFileCopy.receive(over: openJob(.exec(pack)), into: folder, limit: limit, onProgress: onProgress)
        // The archive is the guest's word: only what was asked for is taken from it.
        return try names.map { name in
            let file = folder.appending(path: name)
            var information = stat()
            guard lstat(file.path, &information) == 0 else { throw GuestJobError.refused("The guest sent something else than what was asked for.") }
            return file
        }
    }
}

/// An archive of files on this Mac, on its way to a command in the guest that unpacks it.
enum GuestFileCopy {
    /// What this Mac's `tar` is run with: macOS keeps its tar from adding files of its own with this.
    private static let environment = ["COPYFILE_DISABLE": "1"]
    /// As much of what `tar` says about files it couldn't read as is shown.
    private static let longestComplaint = 2000

    /// The arguments for this Mac's `tar` that packs the files named on its input, in `folder` when there is
    /// one. The names aren't arguments: macOS hands a program its arguments with accents apart from their
    /// letters, and they would arrive so.
    private static func arguments(under folder: String?) -> [String] {
        var arguments = ["--no-xattrs", "--no-mac-metadata"]
        if let folder {
            // Names begin with `./` here, and with the folder in the archive. A link's target stays as it is.
            arguments += ["-s", ",^\\./,\(folder)/,S"]
        }
        return arguments + ["-T", "-", "-cf", "-"]
    }

    /// What this Mac's `tar` reads to pack `files`, a line each: each from its own folder, under its own name.
    /// Throws for a name that a line can't hold.
    static func names(packing files: [URL]) throws -> Data {
        var lines: [String] = []
        for file in files {
            let folder = file.deletingLastPathComponent().path
            let name = name(of: file)
            // Tar takes either for the end of a line.
            guard !(folder + name).unicodeScalars.contains(where: { $0 == "\n" || $0 == "\r" }) else {
                throw GuestJobError.refused("“\(name)” can't be copied: its name or its folder's has a line break in it.")
            }
            // A `-C` line changes the folder for the names after it. `./` keeps a name from reading as one.
            lines += ["-C", folder, "./" + name]
        }
        return Data(lines.map { $0 + "\n" }.joined().utf8)
    }

    /// The name `file` arrives under in the guest. Foundation hands a name's accents apart from their
    /// letters, and other systems write them together, as Windows' `tar` unpacks them whatever the
    /// archive says. This Mac's file systems find a file by either.
    static func name(of file: URL) -> String {
        file.lastPathComponent.precomposedStringWithCanonicalMapping
    }

    /// Throws if `copy`, or anything in it when it is a folder, is a link that leads outside it at any step.
    /// A link in a guest's archive keeps its target, which on this Mac is this Mac's file of that name: an
    /// app that reads the copy would read it. Links are followed within the copy only, so that where they
    /// lead stays the same wherever the copy is moved, under whatever name.
    static func refuseLinksOut(of copy: URL) throws {
        var links: [[String]] = []
        if try copy.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
            links.append([])
        } else if let items = FileManager.default.enumerator(atPath: copy.path) {
            while let item = items.nextObject() as? String {
                if items.fileAttributes?[.type] as? FileAttributeType == .typeSymbolicLink {
                    links.append(item.split(separator: "/").map(String.init))
                }
            }
        }
        for link in links where !leadsInside(link, of: copy) {
            let name = link.last ?? copy.lastPathComponent
            throw GuestJobError.refused("“\(name)” is a link to something outside what was dragged, which this Mac doesn't take from a guest.")
        }
    }

    /// Whether the link at `link`, the names that lead to it from `root`, leads somewhere in `root` without
    /// stepping out of it on the way. What it leads to need not be there.
    private static func leadsInside(_ link: [String], of root: URL) -> Bool {
        // The copy itself as a link leads out of it.
        guard !link.isEmpty else { return false }
        var folder = Array(link.dropLast())
        var ahead = [String]()
        var followed = 0
        var next: [String]? = link
        while true {
            if let path = next {
                // The link's target, read from the folder the link is in.
                followed += 1
                guard followed <= 32,
                      let target = try? FileManager.default.destinationOfSymbolicLink(atPath: root.appending(path: path.joined(separator: "/")).path),
                      !target.hasPrefix("/")
                else { return false }
                ahead = target.split(separator: "/").map(String.init) + ahead
                next = nil
            }
            guard !ahead.isEmpty else { return true }
            let name = ahead.removeFirst()
            switch name {
            case ".", "":
                continue
            case "..":
                guard !folder.isEmpty else { return false }
                folder.removeLast()
            default:
                let path = folder + [name]
                let isLink = (try? FileManager.default.attributesOfItem(atPath: root.appending(path: path.joined(separator: "/")).path)[.type]) as? FileAttributeType == .typeSymbolicLink
                if isLink { next = path } else { folder = path }
            }
        }
    }

    /// Where `path` in a guest of `family` is: the folder it is in, and its name there. `nil` for what isn't
    /// the full path of something in a folder.
    static func place(of path: String, on family: GuestFamily) -> (folder: String, name: String)? {
        let separators: Set<Character> = family == .windows ? ["\\", "/"] : ["/"]
        guard let last = path.lastIndex(where: separators.contains) else { return nil }
        let name = String(path[path.index(after: last)...])
        var folder = String(path[..<last])
        guard DroppedItem(name: name, isFolder: false).hasPlainName else { return nil }
        switch family {
        case .windows:
            // A drive, or a computer on the network: `C:` alone would be the folder last used there.
            guard folder.contains(":") || path.hasPrefix(#"\\"#) else { return nil }
            if folder.hasSuffix(":") { folder += #"\"# }
        case .macOS, .linux:
            guard path.hasPrefix("/") else { return nil }
            if folder.isEmpty { folder = "/" }
        }
        return (folder, name)
    }

    /// Estimates the byte size of the tar archive that `send` will produce for `files`.
    /// Intended to run off the main actor. Returns `nil` if cancelled.
    static func estimatedArchiveSize(of files: [URL]) -> UInt64? {
        func roundedBlock(_ size: Int64) -> UInt64 {
            guard size > 0 else { return 0 }
            return (UInt64(size) + 511) & ~511
        }
        var total: UInt64 = 1024
        for file in files {
            if Task.isCancelled { return nil }
            var info = stat()
            guard lstat(file.path, &info) == 0 else { continue }
            let kind = info.st_mode & S_IFMT
            total += 512
            if kind == S_IFREG {
                total += roundedBlock(info.st_size)
            } else if kind == S_IFDIR,
                      let enumerator = FileManager.default.enumerator(
                          at: file, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey], options: []
                      ) {
                while let item = enumerator.nextObject() as? URL {
                    if Task.isCancelled { return nil }
                    total += 512
                    if let values = try? item.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
                       values.isRegularFile == true, values.isSymbolicLink != true,
                       let size = values.fileSize {
                        total += roundedBlock(Int64(size))
                    }
                }
            }
        }
        return total
    }

    /// Packs `files` and sends them as the input of the job on `connection`, until the job ends. With a
    /// `folder`, the names in the archive begin with it.
    static func send(
        _ files: [URL], under folder: String? = nil, over connection: FileHandle,
        onProgress: (@Sendable (UInt64) -> Void)? = nil
    ) async throws {
        let descriptor = connection.fileDescriptor
        _ = fcntl(descriptor, F_SETNOSIGPIPE, 1)
        let names = try names(packing: files)
        let list = Pipe()
        let archive = Pipe()
        let complaints = Pipe()
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = arguments(under: folder)
        tar.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        tar.standardInput = list
        tar.standardOutput = archive
        tar.standardError = complaints
        try tar.run()
        // The pipes' other ends are tar's alone, so that tar's end is the end of what they carry.
        try list.fileHandleForReading.close()
        try archive.fileHandleForWriting.close()
        try complaints.fileHandleForWriting.close()
        let input = list.fileHandleForWriting
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
        // Tar reads the names as it packs, and a long list doesn't fit in the pipe at once. A tar that
        // ends before it has read them all says why.
        Thread.detachNewThread {
            try? input.write(contentsOf: names)
            try? input.close()
        }

        let outcome: Result<Void, any Error> = await withTaskCancellationHandler {
            // The archive is passed on, and the job read, by threads of their own: not the main actor,
            // and none of the few that everything else that waits here shares.
            await withCheckedContinuation { continuation in
                Thread.detachNewThread {
                    continuation.resume(returning: carry(archive.fileHandleForReading, complaints.fileHandleForReading, of: tar, over: descriptor, onProgress: onProgress))
                }
            }
        } onCancel: {
            // What waits on the connection, here and in the guest, stops at once.
            shutdown(descriptor, SHUT_RDWR)
            tar.terminate()
        }
        try Task.checkCancellation()
        try withExtendedLifetime(connection) { try outcome.get() }
    }

    /// Passes the archive on as the job's input and reads the job to its end. Waits for both.
    private static func carry(
        _ archive: FileHandle, _ complaints: FileHandle, of tar: Process, over descriptor: Int32,
        onProgress: (@Sendable (UInt64) -> Void)?
    ) -> Result<Void, any Error> {
        let work = DispatchGroup()
        work.enter()
        Thread.detachNewThread {
            defer { work.leave() }
            var buffer = [UInt8](repeating: 0, count: JobFrame.maximumPayloadLength)
            var isSending = true
            var sent: UInt64 = 0
            var lastReport = ContinuousClock.now - .seconds(1)
            while true {
                let count = read(archive.fileDescriptor, &buffer, buffer.count)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { break }
                // A guest that stopped taking it still has the rest read, or tar would wait for good.
                if isSending {
                    if JobFrame.write(.input, Data(buffer[0..<count]), to: descriptor) {
                        sent += UInt64(count)
                        if let onProgress {
                            let now = ContinuousClock.now
                            if now - lastReport >= .milliseconds(100) {
                                lastReport = now
                                onProgress(sent)
                            }
                        }
                    } else {
                        isSending = false
                    }
                }
            }
            // An empty frame is the end of the input.
            if isSending {
                if let onProgress, sent > 0 { onProgress(sent) }
                JobFrame.write(.input, to: descriptor)
            }
        }
        // Read as it comes, so that a tar with much to say about files it can't read goes on packing.
        let said = Complaints()
        work.enter()
        Thread.detachNewThread {
            defer { work.leave() }
            let data = complaints.readDataToEndOfFile()
            said.text.withLock { $0 = data }
        }

        let end = readEnd(from: descriptor)
        if end.error != nil || end.status != 0 {
            tar.terminate()
        }
        work.wait()
        tar.waitUntilExit()
        if let error = end.shownError {
            return .failure(GuestJobError.refused(error))
        }
        guard end.status == 0 else {
            return .failure(GuestJobError.refused("The guest couldn't unpack the files (tar ended with \(end.status.map(String.init) ?? "a signal"))."))
        }
        guard tar.terminationReason == .exit, tar.terminationStatus == 0 else {
            let text = said.text.withLock { String(decoding: $0.prefix(longestComplaint), as: UTF8.self) }
            let complaint = ShownText.line(text, limit: GuestJobError.longestReason)
            return .failure(GuestJobError.refused(complaint.isEmpty ? "Some of the files couldn't be read on this Mac." : complaint))
        }
        return .success(())
    }

    /// Unpacks into `folder` the archive that the job on `connection` packs in the guest, until the job
    /// ends. This Mac's `tar` unpacks nothing outside the folder: no name that begins at the top of the
    /// disk or goes up with `..`, and nothing by way of a link. Gives up once the archive is longer than
    /// `limit` bytes.
    static func receive(
        over connection: FileHandle, into folder: URL, limit: Int,
        onProgress: (@Sendable (UInt64) -> Void)? = nil
    ) async throws {
        let descriptor = connection.fileDescriptor
        let archive = Pipe()
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-xf", "-", "-C", folder.path]
        tar.standardInput = archive
        tar.standardOutput = FileHandle.nullDevice
        tar.standardError = FileHandle.nullDevice
        try tar.run()
        // The pipe's other end is tar's alone, so that tar sees the archive end when this end closes.
        try archive.fileHandleForReading.close()
        let input = archive.fileHandleForWriting
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)

        let outcome: Result<Void, any Error> = await withTaskCancellationHandler {
            // The job is read, and the archive passed on, by a thread of its own: not the main actor, and
            // none of the few that everything else that waits here shares.
            await withCheckedContinuation { continuation in
                Thread.detachNewThread {
                    continuation.resume(returning: unpack(from: descriptor, into: input, by: tar, limit: limit, onProgress: onProgress))
                }
            }
        } onCancel: {
            shutdown(descriptor, SHUT_RDWR)
            tar.terminate()
        }
        try Task.checkCancellation()
        try withExtendedLifetime(connection) { try outcome.get() }
    }

    /// Passes the job's output on to `tar` until the job ends, and waits for `tar`.
    private static func unpack(
        from descriptor: Int32, into input: FileHandle, by tar: Process, limit: Int,
        onProgress: (@Sendable (UInt64) -> Void)?
    ) -> Result<Void, any Error> {
        var received = 0
        var end: JobEnd?
        var isTaking = true
        var lastReport = ContinuousClock.now - .seconds(1)
        while end == nil, received <= limit, let frame = try? JobFrame.read(from: descriptor) {
            switch frame.kind {
            case .output:
                received += frame.payload.count
                // A tar that gave up takes no more. How it ended says why.
                if isTaking, received <= limit {
                    if (try? input.write(contentsOf: frame.payload)) == nil {
                        isTaking = false
                    } else if let onProgress {
                        let now = ContinuousClock.now
                        if now - lastReport >= .milliseconds(100) {
                            lastReport = now
                            onProgress(UInt64(received))
                        }
                    }
                }
            case .end:
                end = frame.end ?? .success
            case .input, .errorOutput:
                break
            }
        }
        try? input.close()
        if end == nil {
            tar.terminate()
        }
        tar.waitUntilExit()
        guard received <= limit else {
            return .failure(GuestJobError.refused("The files copied in the guest are more than can be copied to this Mac at once."))
        }
        guard let end else {
            return .failure(GuestJobError.refused("The connection to the guest was lost before the files were all here."))
        }
        if let error = end.shownError {
            return .failure(GuestJobError.refused(error))
        }
        guard end.status == 0 else {
            return .failure(GuestJobError.refused("The guest couldn't pack the files (tar ended with \(end.status.map(String.init) ?? "a signal"))."))
        }
        guard tar.terminationReason == .exit, tar.terminationStatus == 0 else {
            return .failure(GuestJobError.refused("The files from the guest couldn't be unpacked on this Mac."))
        }
        if let onProgress, received > 0 { onProgress(UInt64(received)) }
        return .success(())
    }

    final class ByteTotals: Sendable {
        let state = Mutex<(completed: UInt64, current: UInt64)>((0, 0))
    }

    private final class Complaints: Sendable {
        let text = Mutex(Data())
    }

    /// Reads the job's frames to its end. A connection that is lost is a job that failed.
    private static func readEnd(from descriptor: Int32) -> JobEnd {
        while true {
            guard let frame = try? JobFrame.read(from: descriptor) else {
                return .failure("The connection to the guest was lost before the files were all there.")
            }
            if frame.kind == .end {
                return frame.end ?? .success
            }
        }
    }
}
