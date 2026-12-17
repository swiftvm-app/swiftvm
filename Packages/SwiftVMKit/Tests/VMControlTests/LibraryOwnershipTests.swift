import Foundation
import Testing
@testable import SwiftVMProtocol
@testable import VMControl

@Suite struct LibraryOwnershipTests {
    // Keep the path short enough for a Unix socket.
    private let directory = URL(fileURLWithPath: "/tmp/swiftvm-\(UUID().uuidString)", isDirectory: true)
    private var socket: URL { directory.appending(path: "control.sock") }
    private var lock: URL { directory.appending(path: "library.lock") }

    @Test func aCrashLeavesTheSameLockAndAReusableSocket() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        await #expect(processExitsWith: .success) { [socket = socket as URL] in
            let server = try ControlServer(socketURL: socket, handler: { _ in ControlResponse(ok: true) })
            // Skip Swift cleanup so the next copy finds the socket left behind.
            withExtendedLifetime(server) { _exit(0) }
        }
        var before = stat()
        try #require(lstat(lock.path, &before) == 0)
        try #require(FileManager.default.fileExists(atPath: socket.path))
        let server = try ControlServer(socketURL: socket, handler: { _ in ControlResponse(ok: true) })
        defer { withExtendedLifetime(server) {} }
        var after = stat()
        try #require(lstat(lock.path, &after) == 0)
        #expect(before.st_dev == after.st_dev && before.st_ino == after.st_ino)
    }

    @Test func aSocketBoundByAnOlderAppIsBusyEvenBeforeItListens() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let listener = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(listener >= 0)
        defer { close(listener) }
        var address = try ControlSocket.address(for: socket)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(bound == 0)
        #expect(throws: ControlSocketError.inUse) { try LibraryOwnership(socketURL: socket) }
        #expect(throws: ControlSocketError.inUse) { try ControlSocket.listen(at: socket) }
        #expect(FileManager.default.fileExists(atPath: socket.path))
    }

    @Test func unsafeFilesAreNotReplacedOrRepaired() throws {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }
        try #require(chmod(directory.path, 0o775) == 0)
        #expect(throws: LibraryOwnership.Problem.unsafeDirectory) { try LibraryOwnership(socketURL: socket) }
        #expect(!files.fileExists(atPath: lock.path))
        try #require(chmod(directory.path, 0o700) == 0)

        let target = directory.appending(path: "keep")
        try Data("keep".utf8).write(to: target)
        try files.createSymbolicLink(at: lock, withDestinationURL: target)
        #expect(throws: ControlSocketError.self) { try LibraryOwnership(socketURL: socket) }
        try files.removeItem(at: lock)
        try files.linkItem(at: target, to: lock)
        #expect(throws: LibraryOwnership.Problem.unsafeFile) { try LibraryOwnership(socketURL: socket) }
        try files.removeItem(at: lock)
        try #require(mkfifo(lock.path, 0o600) == 0)
        #expect(throws: LibraryOwnership.Problem.unsafeFile) { try LibraryOwnership(socketURL: socket) }
        try files.removeItem(at: lock)
        try files.moveItem(at: target, to: socket)
        #expect(throws: ControlSocketError.unsafeSocket) { try LibraryOwnership(socketURL: socket) }
        #expect(try String(contentsOf: socket, encoding: .utf8) == "keep")
    }

    @Test func accessListsCanAllowWritesEvenWhenTheModeDoesNot() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let writers = try #require(acl_from_text("!#acl 1\ngroup::everyone::allow:write,delete_child\n"))
        let readers = try #require(acl_from_text("!#acl 1\ngroup::everyone::allow:read\n"))
        defer { acl_free(UnsafeMutableRawPointer(writers)); acl_free(UnsafeMutableRawPointer(readers)) }
        try #require(acl_set_file(directory.path, ACL_TYPE_EXTENDED, writers) == 0)
        #expect(throws: LibraryOwnership.Problem.unsafeDirectory) { try LibraryOwnership(socketURL: socket) }
        try #require(acl_set_file(directory.path, ACL_TYPE_EXTENDED, readers) == 0)
        _ = try LibraryOwnership(socketURL: socket)
        try #require(acl_set_file(lock.path, ACL_TYPE_EXTENDED, writers) == 0)
        #expect(throws: LibraryOwnership.Problem.unsafeFile) { try LibraryOwnership(socketURL: socket) }
    }

    @Test(.timeLimit(.minutes(1))) func aRequestKeepsTheLibraryUntilItFinishes() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let progress = AsyncThrowingStream.makeStream(of: Bool.self)
        let finish = AsyncStream.makeStream(of: Void.self)
        defer { finish.continuation.finish() }
        var server: ControlServer? = try ControlServer(socketURL: socket, handler: { _ in
            progress.continuation.yield(true)
            for await _ in finish.stream { break }
            return ControlResponse(ok: true)
        })
        Thread.detachNewThread { [socket] in
            do {
                let response = try ControlClient(socketURL: socket).send(ControlRequest(command: .list))
                progress.continuation.yield(response.ok)
                progress.continuation.finish()
            } catch { progress.continuation.finish(throwing: error) }
        }
        var steps = progress.stream.makeAsyncIterator()
        try #require(try await steps.next() == true)
        withExtendedLifetime(server) {}
        server = nil
        #expect(!FileManager.default.fileExists(atPath: socket.path))
        #expect(throws: ControlSocketError.inUse) { try LibraryOwnership(socketURL: socket) }
        finish.continuation.finish()
        #expect(try await steps.next() == true)

        let deadline = ContinuousClock.now + .seconds(3)
        while true {
            do {
                _ = try LibraryOwnership(socketURL: socket)
                return
            } catch ControlSocketError.inUse where .now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
    }
}
