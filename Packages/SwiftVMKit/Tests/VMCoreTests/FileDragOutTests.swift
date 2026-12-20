import Foundation
import GuestChannel
import SwiftVMProtocol
import Testing
@testable import VMCore

/// Files dragged out of a guest: the Mac drags on only what the guest says it drags, and lets go of the
/// guest's button only once its own drag has taken over.
@MainActor
@Suite struct FileDragOutTests {
    /// A guest that watches for a drag when asked, and says what it was asked, in order, along with what
    /// its mouse button did.
    private final class Guest: DragOutSource {
        let family = GuestFamily.linux
        var said: [String] = []
        var paths: [String] = []
        var refusal: (any Error)?
        var copyFails = false
        /// Keeps each copy from ending until it is false again.
        var holdsCopies = false
        private(set) var copies: [String] = []
        /// How many copies are being made, and the most there were at once.
        private(set) var copying = 0
        private(set) var mostCopying = 0
        /// Who is told what a drag that comes to an edge drags, once the guest watches.
        private var caught: (@MainActor ([String]) -> Void)?

        func catchDrag(caught: @escaping @MainActor ([String]) -> Void) async throws {
            said.append("catch")
            if let refusal { throw refusal }
            self.caught = caught
        }

        /// A drag of ``paths`` comes to an edge of the screen.
        func drags() {
            caught?(paths)
        }

        func copy(_ path: String, into folder: URL, onProgress: @escaping @Sendable (UInt64) -> Void) async throws -> URL {
            copies.append(path)
            copying += 1
            mostCopying = max(mostCopying, copying)
            defer { copying -= 1 }
            onProgress(UInt64(path.utf8.count))
            let deadline = ContinuousClock.now + .seconds(10)
            while holdsCopies, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            let copied = folder.appending(path: (path as NSString).lastPathComponent)
            try Data(path.utf8).write(to: copied)
            // What had arrived by then is there.
            if copyFails { throw CopyFailed() }
            return copied
        }

        func input(_ input: FileDrop.Input) {
            switch input {
            case .move(let point): said.append("move \(Int(point.x)),\(Int(point.y))")
            case .press(let point): said.append("press \(Int(point.x)),\(Int(point.y))")
            case .drag(let point): said.append("drag \(Int(point.x)),\(Int(point.y))")
            case .release(let point): said.append("release \(Int(point.x)),\(Int(point.y))")
            }
        }
    }

    /// What a drag came back with, if it has.
    private final class Heard {
        var items: [(path: String, name: String, copy: URL)]?
    }

    private struct CopyFailed: Error {}

    private let staging = FileManager.default.temporaryDirectory.appending(path: "swiftvm-drag-\(UUID())")

    private func drag(_ guest: Guest) -> FileDragOut {
        FileDragOut(source: guest, input: { guest.input($0) }, staging: staging)
    }

    /// Watches with `drag`, and has the guest's drag come to an edge. What the drag came back with.
    private func caught(by drag: FileDragOut, _ guest: Guest) async -> [(path: String, name: String, copy: URL)] {
        let heard = Heard()
        await drag.start { heard.items = $0 }
        guest.drags()
        return heard.items ?? []
    }

    @Test func aDragOfFilesAtAnEdgeIsTheMacsToTakeOverWhichLetsGoOfTheGuestsButtonThere() async throws {
        defer { try? FileManager.default.removeItem(at: staging) }
        let guest = Guest()
        guest.paths = ["/home/username/notes.txt", "/home/username/Pictures"]
        let drag = drag(guest)

        let items = await caught(by: drag, guest)
        #expect(items.map(\.path) == guest.paths)
        #expect(items.map(\.name) == ["notes.txt", "Pictures"])
        // The guest's pointer is the Mac's until its drag takes over.
        #expect(guest.said == ["catch"])

        drag.handOver(at: CGPoint(x: 0, y: 20))
        // Moved there first, so that the guest's drag ends over what refuses it.
        #expect(await eventually { guest.said == ["catch", "drag 0,20", "release 0,20"] })
        // The copies' places stay, for the Mac's drag.
        #expect(items.allSatisfy { FileManager.default.fileExists(atPath: $0.copy.path) })
    }

    @Test(arguments: [false, true]) func aDragTheMacDoesntTakeOverStaysTheGuests(_ guestCantWatch: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: staging) }
        let guest = Guest()
        guest.paths = ["/home/username/notes.txt"]
        if guestCantWatch { guest.refusal = DropError("Nobody is logged in at the screen.") }
        let drag = drag(guest)
        let heard = Heard()
        #expect(await drag.start { heard.items = $0 } == !guestCantWatch)
        guest.drags()
        let items = heard.items ?? []

        drag.cancel()
        drag.handOver(at: CGPoint(x: 0, y: 20))
        // The button is the Mac's to let go of, and nothing holds a copy's place.
        #expect(!guest.said.contains { $0.hasPrefix("release") })
        #expect(items.allSatisfy { !FileManager.default.fileExists(atPath: $0.copy.deletingLastPathComponent().path) })
    }

    @Test func aDragThatComesToAnEdgeOnlyOnceTheButtonIsLetGoOfIsNothing() async {
        let guest = Guest()
        guest.paths = ["/home/username/notes.txt"]
        let drag = drag(guest)
        let heard = Heard()
        await drag.start { heard.items = $0 }

        drag.cancel()
        guest.drags()
        #expect(heard.items == nil)
        #expect(drag.items.isEmpty)
    }

    @Test(arguments: [
        ["/home/username/notes.txt", "other.txt"],
        ["/home/username/notes.txt", "/home/username/Folder/"],
        ["/home/username/notes.txt", "/home/username/.."],
        ["/home/username/notes.txt", "/home/username/notes.txt"],
    ])
    func aListThatTheMacCantTakeAsItIsIsRefusedWhole(_ paths: [String]) async {
        let guest = Guest()
        guest.paths = paths
        let drag = drag(guest)
        let heard = Heard()
        await drag.start { heard.items = $0 }
        guest.drags()

        // Said, so that the guest's pointer is the Mac's again.
        #expect(heard.items?.isEmpty == true)
        #expect(drag.items.isEmpty)
        drag.handOver(at: CGPoint(x: 0, y: 20))
        #expect(!guest.said.contains { $0.hasPrefix("release") })
        await #expect(throws: DropError.self) { try await drag.copy(paths[0]) }
        #expect(guest.copies.isEmpty)
    }

    @Test func onlyACaughtFileIsCopiedOnceToWhereItWasSaidToBeAndAFailedCopyLeavesNothing() async throws {
        defer { try? FileManager.default.removeItem(at: staging) }
        let guest = Guest()
        guest.paths = ["/home/username/notes.txt"]
        let drag = drag(guest)
        let place = try #require(await caught(by: drag, guest).first?.copy)
        // Something is there from the start, for apps that take only what is there.
        #expect(try Data(contentsOf: place).isEmpty)

        await #expect(throws: DropError.self) { try await drag.copy("/home/username/.ssh/id_ed25519") }
        #expect(guest.copies.isEmpty)

        // Where the copy was said to be as the drag began, with nothing beside it once it is there.
        #expect(try await drag.copy(guest.paths[0]) == place)
        #expect(try await drag.copy(guest.paths[0]) == place)
        #expect(guest.copies == guest.paths)
        #expect(try Data(contentsOf: place) == Data(guest.paths[0].utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: place.deletingLastPathComponent().path) == ["notes.txt"])

        guest.copyFails = true
        let failing = self.drag(guest)
        let failed = try #require(await caught(by: failing, guest).first?.copy)
        await #expect(throws: CopyFailed.self) { try await failing.copy(guest.paths[0]) }
        #expect(await eventually { !FileManager.default.fileExists(atPath: failed.deletingLastPathComponent().path) })
    }

    @Test func onlyAFewFilesAreCopiedAtOnceAndAnAbandonedDragCopiesNoMore() async throws {
        defer { try? FileManager.default.removeItem(at: staging) }
        let guest = Guest()
        guest.paths = (1...10).map { "/home/username/\($0).txt" }
        guest.holdsCopies = true
        let drag = drag(guest)
        let items = await caught(by: drag, guest)
        #expect(items.count == 10)
        drag.handOver(at: CGPoint(x: 0, y: 20))

        let copies = guest.paths.dropLast().map { path in Task { try await drag.copy(path) } }
        #expect(await eventually { guest.copying == 4 })
        drag.abandon()
        guest.holdsCopies = false
        for copy in copies { _ = try? await copy.value }

        #expect(guest.mostCopying == 4)
        #expect(guest.copies.count == 4)
        // Nor is one asked for afterwards.
        await #expect(throws: CancellationError.self) { try await drag.copy(guest.paths[9]) }
        #expect(guest.copies.count == 4)
        // Nothing is left of any of them.
        #expect(await eventually { items.allSatisfy { !FileManager.default.fileExists(atPath: $0.copy.deletingLastPathComponent().path) } })
    }

    @Test func aSweepDeletesOnlyCopiesLeftLongAgoThatAreNoLongerBeingMade() throws {
        defer { try? FileManager.default.removeItem(at: staging) }
        let folders = ["old", "filling", "recent"].map { staging.appending(path: $0, directoryHint: .isDirectory) }
        for folder in folders {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let later = Date().addingTimeInterval(FileDragOut.keptFor + 60)
        try FileManager.default.setAttributes([.creationDate: Date().addingTimeInterval(FileDragOut.keptFor + 120)], ofItemAtPath: folders[2].path)

        FileDragOut.sweep(staging, keeping: [folders[1]], now: later)

        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: staging.path)) == ["filling", "recent"])
    }

    @Test func dragOutReportsProgressWhileCopyingAndClearsWhenDoneOrAbandoned() async throws {
        defer { try? FileManager.default.removeItem(at: staging) }
        let guest = Guest()
        guest.paths = ["/home/username/notes.txt"]
        guest.holdsCopies = true
        let drag = drag(guest)
        var updates: [FileTransferProgress?] = []
        drag.onProgress = { updates.append($0) }

        _ = await caught(by: drag, guest)
        drag.handOver(at: CGPoint(x: 0, y: 20))
        let task = Task { try await drag.copy(guest.paths[0]) }
        #expect(await eventually { updates.contains { ($0?.bytesTransferred ?? 0) > 0 } })
        let active = try #require(updates.compactMap { $0 }.last)
        #expect(active.direction == .fromGuest)
        #expect(active.itemCount == 1)
        #expect(active.itemName == "notes.txt")
        #expect(active.totalBytes == nil)

        guest.holdsCopies = false
        _ = try await task.value
        #expect(updates.last == .some(nil))
    }
}

/// A guest's links, in a copy that any app on this Mac may be given.
@Suite struct CopiedLinkTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "swiftvm-links-\(UUID())", directoryHint: .isDirectory)

    @Test(arguments: [
        ("../../outside.txt", false), ("/etc/hosts", false), ("../../Folder/notes.txt", false), ("up/../Folder/notes.txt", false),
        ("notes.txt", true), ("Inner/../notes.txt", true), ("up/notes.txt", true), ("missing.txt", true),
    ])
    func aLinkInACopiedFolderIsTakenOnlyIfItStaysInsideIt(_ target: String, _ isTaken: Bool) throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let copy = folder.appending(path: "Folder", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: copy.appending(path: "Inner"), withIntermediateDirectories: true)
        try Data().write(to: copy.appending(path: "notes.txt"))
        try Data().write(to: folder.appending(path: "outside.txt"))
        // A link to the copy itself, which another link may go through.
        try FileManager.default.createSymbolicLink(atPath: copy.appending(path: "Inner/up").path, withDestinationPath: "..")
        try FileManager.default.createSymbolicLink(atPath: copy.appending(path: "Inner/link").path, withDestinationPath: target)

        if isTaken {
            try GuestFileCopy.refuseLinksOut(of: copy)
        } else {
            #expect(throws: GuestJobError.self) { try GuestFileCopy.refuseLinksOut(of: copy) }
        }
    }

    @Test func aCopyThatIsItselfALinkIsRefused() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appending(path: "notes.txt"))
        let copy = folder.appending(path: "report.pdf")
        try FileManager.default.createSymbolicLink(atPath: copy.path, withDestinationPath: "notes.txt")

        #expect(throws: GuestJobError.self) { try GuestFileCopy.refuseLinksOut(of: copy) }
    }
}

/// What the app's end of the agent's line makes of an agent that watches for a drag.
@MainActor
@Suite struct DragCatchTests {
    private static let paths = ["/home/username/notes.txt"]

    /// What a catch heard of the drag, if it has.
    private final class Heard {
        var paths: [String]?
    }

    private let agent = GuestAgent()

    /// The guest's end of a line to an agent that watches for drags.
    private func connect() async throws -> FileHandle {
        var descriptors: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0)
        var app: FileHandle? = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
        let peer = FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
        try #require(fcntl(peer.fileDescriptor, F_SETFL, O_NONBLOCK) == 0)
        try say(.hello(AgentHello(agent: "test", features: [GuestFeature.fileDragOut])), to: peer)
        // One line only: a guest that hangs up doesn't answer again.
        agent.start {
            guard let line = app else { throw POSIXError(.ECONNREFUSED) }
            app = nil
            return line
        }
        try #require(await agent.waitUntilConnected(timeout: .seconds(5)))
        return peer
    }

    private func say(_ message: AgentMessage, to peer: FileHandle) throws {
        try peer.write(contentsOf: GuestMessageCoding.line(for: message))
    }

    /// Asks the guest to watch for a drag, and returns the request's id as the guest reads it, the answer
    /// to come, and what is heard of the drag.
    private func catchDrag(on peer: FileHandle) async throws -> (Int, Task<Result<Void, GuestJobError>?, Never>, Heard) {
        let heard = Heard()
        let watching = Task { [agent] in
            await agent.catchDrag { heard.paths = $0 }
        }
        let deadline = ContinuousClock.now + .seconds(5)
        var framer = GuestMessageFramer()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while ContinuousClock.now < deadline {
            let count = read(peer.fileDescriptor, &buffer, buffer.count)
            if count > 0 {
                for line in try framer.receive(Data(buffer.prefix(count))) {
                    if case .catchDrag(let id) = GuestMessageCoding.message(HostMessage.self, from: line) { return (id, watching, heard) }
                }
            } else {
                try #require(count < 0 && (errno == EAGAIN || errno == EINTR))
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        throw POSIXError(.ETIMEDOUT)
    }

    @Test func whatTheDragDragsIsHeardWhenTheGuestSaysIt() async throws {
        defer { agent.stop() }
        let peer = try await connect()
        let (id, watching, heard) = try await catchDrag(on: peer)
        try say(.result(GuestRequestResult(id: id, ok: true)), to: peer)
        #expect(await watching.value.map { (try? $0.get()) != nil } == true)
        #expect(heard.paths == nil)

        try say(.draggedFiles(id: id, paths: Self.paths), to: peer)
        #expect(await eventually { heard.paths == Self.paths })
    }

    @Test func whatTheDragDragsIsKeptWhenItIsSaidBeforeTheAnswerIsTakenIn() async throws {
        defer { agent.stop() }
        let peer = try await connect()
        let (id, watching, heard) = try await catchDrag(on: peer)
        var said = GuestMessageCoding.line(for: AgentMessage.result(GuestRequestResult(id: id, ok: true)))
        said.append(GuestMessageCoding.line(for: AgentMessage.draggedFiles(id: id, paths: Self.paths)))
        try peer.write(contentsOf: said)

        _ = await watching.value
        #expect(await eventually { heard.paths == Self.paths })
    }

    @Test func aSecondCatchTakesThePlaceOfTheFirst() async throws {
        defer { agent.stop() }
        let peer = try await connect()
        let (firstID, firstWatching, first) = try await catchDrag(on: peer)
        try say(.result(GuestRequestResult(id: firstID, ok: true)), to: peer)
        _ = await firstWatching.value
        let (secondID, secondWatching, second) = try await catchDrag(on: peer)
        try say(.result(GuestRequestResult(id: secondID, ok: true)), to: peer)
        _ = await secondWatching.value

        try say(.draggedFiles(id: firstID, paths: Self.paths), to: peer)
        try say(.draggedFiles(id: secondID, paths: Self.paths), to: peer)
        #expect(await eventually { second.paths == Self.paths })
        #expect(first.paths == nil)
    }

    @Test func whatAnotherDragDraggedIsIgnored() async throws {
        defer { agent.stop() }
        let peer = try await connect()
        let (id, watching, heard) = try await catchDrag(on: peer)
        try say(.result(GuestRequestResult(id: id, ok: true)), to: peer)
        _ = await watching.value

        try say(.draggedFiles(id: id + 1, paths: Self.paths), to: peer)
        try say(.draggedFiles(id: id, paths: []), to: peer)
        // A line after them, taken in once they have been.
        try say(.addresses([GuestInterface(name: "enp0s1", mac: "02:00:00:00:00:01", addresses: ["192.0.2.1"])]), to: peer)
        #expect(await eventually { !agent.interfaces.isEmpty })
        #expect(heard.paths == nil)
    }

    @Test func aGuestThatWontWatchSaysWhy() async throws {
        defer { agent.stop() }
        let peer = try await connect()
        let (id, watching, _) = try await catchDrag(on: peer)
        try say(.result(GuestRequestResult(id: id, ok: false, error: "Nobody is logged in.")), to: peer)

        guard case .failure(.refused(let reason)) = await watching.value else {
            Issue.record("The refusal didn't come back as a failure")
            return
        }
        #expect(reason == "Nobody is logged in.")
    }
}

/// Waits for something that happens in a task of its own.
@MainActor
private func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<500 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}
