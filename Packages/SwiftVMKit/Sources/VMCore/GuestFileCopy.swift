import Foundation
import GuestChannel
import Synchronization

extension VirtualMachine {
    /// Copies files and folders from this Mac into a folder in the guest, under their own names, as `cp -R`
    /// would. The folder is in the home folder of whoever is logged in at the guest's screen, and has to be
    /// there already. The files go as archives that this Mac's `tar` packs and the guest's unpacks, as
    /// `swiftvm cp` sends them. Calling it off stops the copy where it is.
    func copyIntoGuest(_ files: [URL], folder: String) async throws {
        func send(_ files: [URL], to unpack: [String]) async throws {
            try await GuestFileCopy.send(files, over: openJob(.exec(.init(arguments: unpack))))
        }
        let unpack = ["/bin/sh", "-c", #"exec tar --no-same-owner -xf - -C "$1""#, "swiftvm-drop", folder]
        switch configuration.os.family {
        case .windows:
            // Windows has tar, but no shell that would leave the archive as it is.
            try await send(files, to: ["tar.exe", "-xf", "-", "-C", folder])
        case .linux:
            try await send(files, to: unpack)
        case .macOS:
            // Finder knows a file by the file itself, not its name, from when a drag first comes over it. Tar
            // would put a new file in place of the empty one a drop begins with, and leave Finder holding one
            // that is gone: a file is written into the one that is there instead. Tar unpacks a folder into
            // the one that is there.
            for file in files {
                let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
                guard attributes[.type] as? FileAttributeType == .typeRegular,
                      let mode = attributes[.posixPermissions] as? Int,
                      let modified = attributes[.modificationDate] as? Date
                else {
                    try await send([file], to: unpack)
                    continue
                }
                try await send([file], to: [
                    "/bin/sh", "-c", #"tar -xOf - > "$1" && chmod "$2" "$1" && touch -m -d "$3" "$1""#, "swiftvm-drop",
                    folder + "/" + GuestFileCopy.name(of: file), String(mode & 0o777, radix: 8), modified.ISO8601Format(),
                ])
            }
        }
    }
}

/// An archive of files on this Mac, on its way to a command in the guest that unpacks it.
enum GuestFileCopy {
    /// What this Mac's `tar` is run with: macOS keeps its tar from adding files of its own with this.
    private static let environment = ["COPYFILE_DISABLE": "1"]
    /// As much of what `tar` says about files it couldn't read as is shown.
    private static let longestComplaint = 2000

    /// The arguments for this Mac's `tar` that packs `files`: each from its own folder, under its own name.
    static func arguments(packing files: [URL]) -> [String] {
        var arguments = ["--no-xattrs", "--no-mac-metadata", "-cf", "-"]
        for file in files {
            // A `-C` among the names changes the folder for the names after it. `./` keeps a name
            // that begins with a dash from reading as an option.
            arguments += ["-C", file.deletingLastPathComponent().path, "./" + name(of: file)]
        }
        return arguments
    }

    /// The name `file` arrives under in the guest. Foundation hands a name's accents apart from their
    /// letters, and other systems write them together, as Windows' `tar` unpacks them whatever the
    /// archive says. This Mac's file systems find a file by either.
    static func name(of file: URL) -> String {
        file.lastPathComponent.precomposedStringWithCanonicalMapping
    }

    /// Packs `files` and sends them as the input of the job on `connection`, until the job ends.
    static func send(_ files: [URL], over connection: FileHandle) async throws {
        let descriptor = connection.fileDescriptor
        _ = fcntl(descriptor, F_SETNOSIGPIPE, 1)
        let archive = Pipe()
        let complaints = Pipe()
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = arguments(packing: files)
        tar.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        tar.standardInput = FileHandle.nullDevice
        tar.standardOutput = archive
        tar.standardError = complaints
        try tar.run()
        // The pipes' other ends are tar's alone, so that tar's end is the end of what they carry.
        try archive.fileHandleForWriting.close()
        try complaints.fileHandleForWriting.close()

        let outcome: Result<Void, any Error> = await withTaskCancellationHandler {
            // The archive is passed on, and the job read, by threads of their own: not the main actor,
            // and none of the few that everything else that waits here shares.
            await withCheckedContinuation { continuation in
                Thread.detachNewThread {
                    continuation.resume(returning: carry(archive.fileHandleForReading, complaints.fileHandleForReading, of: tar, over: descriptor))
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
    private static func carry(_ archive: FileHandle, _ complaints: FileHandle, of tar: Process, over descriptor: Int32) -> Result<Void, any Error> {
        let work = DispatchGroup()
        work.enter()
        Thread.detachNewThread {
            defer { work.leave() }
            var buffer = [UInt8](repeating: 0, count: JobFrame.maximumPayloadLength)
            var isSending = true
            while true {
                let count = read(archive.fileDescriptor, &buffer, buffer.count)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { break }
                // A guest that stopped taking it still has the rest read, or tar would wait for good.
                if isSending, !JobFrame.write(.input, Data(buffer[0..<count]), to: descriptor) {
                    isSending = false
                }
            }
            // An empty frame is the end of the input.
            if isSending {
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
