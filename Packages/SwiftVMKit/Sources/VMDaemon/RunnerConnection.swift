import Foundation
import GuestChannel
import Synchronization

extension RunnerCommand {
    /// Longer lines than this are cut. The scripts print nothing near it, and a guest could print anything.
    private static let longestLine = 1000

    /// Takes over the connection to a command in a guest, until the command ends. Reading it holds a thread.
    init(over connection: FileHandle, log: RunnerLog? = nil) {
        let line = Line(connection)
        // Nobody reads more than the first few lines, and the guest decides how many there are.
        let (lines, continuation) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingOldest(16))
        Thread.detachNewThread {
            var text = Data()
            while let frame = try? JobFrame.read(from: connection.fileDescriptor), frame.kind != .end {
                log?.write(frame.payload)
                guard frame.kind == .output else { continue }
                for byte in frame.payload {
                    if byte == UInt8(ascii: "\n") {
                        continuation.yield(String(decoding: text, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
                        text.removeAll()
                    } else if text.count < Self.longestLine {
                        text.append(byte)
                    }
                }
            }
            continuation.finish()
            line.close()
        }
        self.init(lines: lines, send: { line.send($0) })
    }

    /// The way to the command's input. Writing waits for the guest, on a queue that does nothing else.
    private final class Line: Sendable {
        private let connection: FileHandle
        private let queue = DispatchQueue(label: "SwiftVM runner input")
        private let isClosed = Mutex(false)

        init(_ connection: FileHandle) {
            self.connection = connection
            _ = fcntl(connection.fileDescriptor, F_SETNOSIGPIPE, 1)
        }

        func send(_ text: String) {
            queue.async { [self] in
                guard !isClosed.withLock({ $0 }) else { return }
                JobFrame.write(.input, Data((text + "\n").utf8), to: connection.fileDescriptor)
            }
        }

        func close() {
            // Whatever is still being written ends with this. The number may be another file's once it is closed.
            shutdown(connection.fileDescriptor, SHUT_RDWR)
            queue.sync {
                isClosed.withLock { $0 = true }
                try? connection.close()
            }
        }
    }
}

/// What a copy's runner prints, kept after the copy is gone for whoever looks into a job that went wrong.
///
/// Unchecked because only the thread that reads the runner's output uses it.
final class RunnerLog: @unchecked Sendable {
    private static let longest = 1 << 20
    private static let filesKept = 20

    private let file: URL
    private var handle: FileHandle?
    private var room = longest

    init(file: URL) {
        self.file = file
    }

    func write(_ data: Data) {
        if handle == nil { open() }
        let piece = data.prefix(room)
        room -= piece.count
        // Nothing depends on the log. A disk that is full ends the copy by itself.
        try? handle?.write(contentsOf: piece)
    }

    private func open() {
        let folder = file.deletingLastPathComponent()
        let files = FileManager.default
        try? files.createDirectory(at: folder, withIntermediateDirectories: true)
        let logs = (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let byAge = logs.filter { $0.pathExtension == "log" }.map { log in
            (log, (try? log.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }.sorted { $0.1 > $1.1 }
        for (log, _) in byAge.dropFirst(Self.filesKept - 1) { try? files.removeItem(at: log) }
        files.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
        handle = try? FileHandle(forWritingTo: file)
    }
}
