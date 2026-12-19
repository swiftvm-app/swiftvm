import Foundation
import GuestChannel
import Testing
@testable import VMCore

/// Files dragged from the Mac onto a guest's screen: the guest's mouse button is let go of only once they
/// are all there, and only after the guest has called its drag off when they aren't to be dropped.
@MainActor
@Suite struct FileDropTests {
    /// A machine whose guest does as each test says, and that says what it was asked, in order, along
    /// with what its mouse button did.
    private final class Guest: DropTarget {
        var said: [String] = []
        var refusal: String?
        /// How the copy ends. It goes on until a test says.
        var copied: Result<Void, any Error>?
        var copyStopped = false

        func readyDrop(_ drop: String, items: [DroppedItem]) async throws {
            said.append("ready " + items.map { $0.name + ($0.isFolder ? "/" : "") }.joined(separator: " "))
            if let refusal { throw DropError(refusal) }
        }

        func copy(_ files: [URL], into drop: String) async throws {
            said.append("copy")
            let deadline = ContinuousClock.now + .seconds(10)
            while copied == nil, ContinuousClock.now < deadline {
                guard !Task.isCancelled else {
                    copyStopped = true
                    throw CancellationError()
                }
                try? await Task.sleep(for: .milliseconds(5))
            }
            try copied?.get()
        }

        func cancelDrop(_ drop: String) async {
            said.append("cancel")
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

    private struct CopyFailed: Error, LocalizedError {
        var errorDescription: String? { "The guest's disk is full." }
    }

    private let folder = FileManager.default.temporaryDirectory.appending(path: "swiftvm-drop-\(UUID())")

    private func files() throws -> [URL] {
        let pictures = folder.appending(path: "Pictures")
        try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
        let notes = folder.appending(path: "notes.txt")
        try Data("notes".utf8).write(to: notes)
        return [notes, pictures]
    }

    private func drop(_ guest: Guest) throws -> FileDrop {
        FileDrop(files: try files(), at: CGPoint(x: 10, y: 20), target: guest) { guest.input($0) }
    }

    @Test func theButtonIsLetGoOfOnlyOnceTheFilesAreAllThere() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let guest = Guest()
        let drop = try drop(guest)
        // The Mac's pointer moves on while the guest readies its drag. It is pressed where it is then.
        drop.start()
        drop.move(to: CGPoint(x: 30, y: 40))
        #expect(await eventually { guest.said.contains("press 30,40") })
        drop.move(to: CGPoint(x: 50, y: 60))
        drop.drop(at: CGPoint(x: 70, y: 80))
        #expect(await eventually { guest.said.contains("copy") })
        #expect(guest.said.filter { $0 != "copy" } == ["ready notes.txt Pictures/", "move 28,40", "move 30,40", "press 30,40", "drag 50,60", "drag 70,80"])
        // The Mac's pointer doesn't reach the guest meanwhile: it would let go of the drag.
        try await Task.sleep(for: .milliseconds(50))
        #expect(!guest.said.contains { $0.hasPrefix("release") })
        #expect(drop.holdsPointer)

        guest.copied = .success(())
        #expect(await eventually { !drop.holdsPointer })
        #expect(guest.said.last == "release 70,80")
    }

    @Test func aDragThatLeavesIsCalledOffBeforeTheButtonIsLetGo() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let guest = Guest()
        let drop = try drop(guest)
        drop.start()
        #expect(await eventually { guest.said.contains("press 10,20") })
        drop.cancel()
        #expect(await eventually { !drop.holdsPointer })
        // The guest has seen to it that nothing takes the files, and looks again at what is under the
        // pointer as it moves, before the button is let go of. The copy stops.
        #expect(guest.said.filter { $0 != "copy" } == [
            "ready notes.txt Pictures/", "move 8,20", "move 10,20", "press 10,20", "cancel", "drag 8,20", "drag 10,20", "release 10,20",
        ])
        #expect(await eventually { guest.copyStopped })
    }

    @Test func aDragThatLeavesBeforeItIsReadyIsNeverPressed() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let guest = Guest()
        let drop = try drop(guest)
        drop.start()
        drop.cancel()
        #expect(await eventually { !drop.holdsPointer })
        try await Task.sleep(for: .milliseconds(100))
        #expect(!guest.said.contains { $0.hasPrefix("press") })
    }

    @Test func aDragThatComesBackWaitsForTheOneBeforeToLetGo() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let guest = Guest()
        let first = try drop(guest)
        first.start()
        #expect(await eventually { guest.said.contains("press 10,20") })
        // Out of the window and straight back in: both would press the one button.
        first.cancel()
        let second = FileDrop(files: try files(), at: CGPoint(x: 40, y: 50), target: guest) { guest.input($0) }
        second.start(after: first)
        #expect(await eventually { guest.said.contains("press 40,50") })
        let presses = guest.said.filter { $0 != "copy" }.drop { $0 != "cancel" }
        #expect(Array(presses) == [
            "cancel", "drag 8,20", "drag 10,20", "release 10,20", "ready notes.txt Pictures/", "move 38,50", "move 40,50", "press 40,50",
        ])
    }

    @Test func aDragThatComesAndGoesLeavesTheButtonToTheOneBeforeTillItLetsGo() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let guest = Guest()
        let first = try drop(guest)
        first.start()
        #expect(await eventually { guest.said.contains("press 10,20") })
        first.drop(at: CGPoint(x: 10, y: 20))
        // Another drag comes onto the window and leaves it while the files are still on their way.
        let second = FileDrop(files: try files(), at: CGPoint(x: 40, y: 50), target: guest) { guest.input($0) }
        second.start(after: first)
        second.cancel()
        // The Mac's pointer still doesn't reach the guest: it would let go of the first drag.
        try await Task.sleep(for: .milliseconds(50))
        #expect(second.holdsPointer)

        guest.copied = .success(())
        #expect(await eventually { !second.holdsPointer })
        #expect(guest.said.filter { $0 != "copy" }.suffix(2) == ["drag 10,20", "release 10,20"])
        #expect(guest.said.filter { $0.hasPrefix("ready") }.count == 1)
    }

    @Test func aGuestThatWontTakeThemSaysWhyOnceTheyAreLetGoOf() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let guest = Guest()
        guest.refusal = "Nobody is logged in at the screen to drop the files to."
        var refusals: [String] = []
        var failures: [String] = []

        let early = try drop(guest)
        early.onRefusal = { refusals.append($0) }
        early.onFailure = { failures.append($0) }
        early.start()
        #expect(await eventually { !early.holdsPointer })
        // Dragged over the guest, the files show that they can't be dropped there, and say why once they
        // are let go of there.
        #expect(refusals == ["Nobody is logged in at the screen to drop the files to."])
        #expect(failures.isEmpty)
        early.drop(at: CGPoint(x: 1, y: 2))
        #expect(failures == ["Nobody is logged in at the screen to drop the files to."])
        failures = []

        // Let go of before the guest said so, they say why they went nowhere.
        let late = try drop(guest)
        late.onFailure = { failures.append($0) }
        late.start()
        late.drop(at: CGPoint(x: 1, y: 2))
        #expect(await eventually { !late.holdsPointer })
        #expect(failures == ["Nobody is logged in at the screen to drop the files to."])
        #expect(!guest.said.contains { $0.hasPrefix("press") || $0 == "copy" })
    }

    @Test func filesThatDontArriveAreDroppedNowhere() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let guest = Guest()
        let drop = try drop(guest)
        var failures: [String] = []
        drop.onFailure = { failures.append($0) }
        drop.start()
        #expect(await eventually { guest.said.contains("press 10,20") })
        drop.drop(at: CGPoint(x: 0, y: 5))
        guest.copied = .failure(CopyFailed())
        #expect(await eventually { !drop.holdsPointer })
        #expect(guest.said.suffix(4) == ["cancel", "drag 2,5", "drag 0,5", "release 0,5"])
        #expect(failures == ["The guest's disk is full."])
    }

    @Test func itemsArriveUnderTheNameTheirPlaceInTheGuestHas() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Re\u{301}sume\u{301}.txt")
        try Data().write(to: file)
        // Windows' tar writes accents together with their letters, and the guest's place for the file
        // has to have the name that the file arrives under.
        let precomposed = Array("R\u{E9}sum\u{E9}.txt".utf8)
        #expect(try FileDrop.items([file]).map { Array($0.name.utf8) } == [precomposed])
        #expect(GuestFileCopy.arguments(packing: [file]).last.map { Array($0.utf8) } == Array("./".utf8) + precomposed)
    }

    @Test func itemsThatWouldLandInOnePlaceAreNotDropped() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = try files()
        let other = folder.appending(path: "other/notes.txt")
        try FileManager.default.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: other)
        #expect(throws: DropError.self) { try FileDrop.items(files + [other]) }
        #expect(throws: DropError.self) { try FileDrop.items([folder.appending(path: "gone")]) }
    }
}

/// The files that the Mac's tar packs arrive whole in a command that unpacks them, as an agent runs it.
@Suite struct GuestFileCopyTests {
    @Test func theFilesArriveUnderTheirOwnNames() async throws {
        let scratch = FileManager.default.temporaryDirectory.appending(path: "swiftvm-copy-\(UUID())")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let mac = scratch.appending(path: "mac")
        let guest = scratch.appending(path: "guest")
        try FileManager.default.createDirectory(at: mac.appending(path: "one/Folder"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mac.appending(path: "two"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: guest, withIntermediateDirectories: true)
        try Data("inside".utf8).write(to: mac.appending(path: "one/Folder/inside.txt"))
        let large = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0) })
        try large.write(to: mac.appending(path: "two/-dashed"))

        var descriptors: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0)
        let agent = descriptors[1]
        // The agent's end, on a thread of its own: what arrives goes to tar, and the job ends as tar does.
        Thread.detachNewThread {
            let tar = Process()
            tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            tar.arguments = ["-xf", "-", "-C", guest.path]
            let input = Pipe()
            tar.standardInput = input
            try? tar.run()
            while let frame = try? JobFrame.read(from: agent), frame.kind == .input, !frame.payload.isEmpty {
                input.fileHandleForWriting.write(frame.payload)
            }
            try? input.fileHandleForWriting.close()
            tar.waitUntilExit()
            JobFrame.write(.end, JobFrame.end(JobEnd(status: tar.terminationStatus)).payload, to: agent)
            close(agent)
        }
        let connection = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
        try await GuestFileCopy.send([mac.appending(path: "one/Folder"), mac.appending(path: "two/-dashed")], over: connection)

        #expect(try Data(contentsOf: guest.appending(path: "Folder/inside.txt")) == Data("inside".utf8))
        #expect(try Data(contentsOf: guest.appending(path: "-dashed")) == large)
    }
}

/// Waits for something that happens in a task of its own.
@MainActor
private func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<300 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}
