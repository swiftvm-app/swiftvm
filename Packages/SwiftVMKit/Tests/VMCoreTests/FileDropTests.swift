import Foundation
import GuestChannel
import SwiftVMProtocol
import Synchronization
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

        func copy(_ files: [URL], into drop: String, onProgress: @escaping @Sendable (UInt64) -> Void) async throws {
            said.append("copy")
            onProgress(1024)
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

    @Test func dropReportsProgressWhileCopyingAndClearsWhenDone() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let guest = Guest()
        let drop = try drop(guest)
        var updates: [FileTransferProgress?] = []
        drop.onProgress = { updates.append($0) }

        drop.start()
        #expect(await eventually { updates.contains { ($0?.bytesTransferred ?? 0) >= 1024 && $0?.totalBytes != nil } })
        let active = try #require(updates.compactMap { $0 }.last)
        #expect(active.direction == .toGuest)
        #expect(active.itemCount == 2)
        #expect(active.itemName == nil)
        #expect(active.fraction != nil)

        drop.drop(at: CGPoint(x: 10, y: 20))
        guest.copied = .success(())
        #expect(await eventually { !drop.holdsPointer && updates.last == .some(nil) })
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
        let accented = mac.appending(path: "two/Re\u{301}sume\u{301}.txt")
        try Data("accented".utf8).write(to: accented)
        let archive = Mutex(Data())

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
                archive.withLock { $0.append(frame.payload) }
                input.fileHandleForWriting.write(frame.payload)
            }
            try? input.fileHandleForWriting.close()
            tar.waitUntilExit()
            JobFrame.write(.end, JobFrame.end(JobEnd(status: tar.terminationStatus)).payload, to: agent)
            close(agent)
        }
        let connection = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
        let sentBytes = Mutex<UInt64>(0)
        try await GuestFileCopy.send([mac.appending(path: "one/Folder"), mac.appending(path: "two/-dashed"), accented], over: connection) { bytes in
            sentBytes.withLock { $0 = max($0, bytes) }
        }
        #expect(sentBytes.withLock { $0 } >= 300_000)

        #expect(try Data(contentsOf: guest.appending(path: "Folder/inside.txt")) == Data("inside".utf8))
        #expect(try Data(contentsOf: guest.appending(path: "-dashed")) == large)
        // Under the name the guest is told, with its accents together with their letters: Linux takes the
        // two for different names.
        let bytes = archive.withLock { $0 }
        #expect(bytes.range(of: Data("./R\u{E9}sum\u{E9}.txt".utf8)) != nil)
        #expect(bytes.range(of: Data("./Re\u{301}sume\u{301}.txt".utf8)) == nil)
    }

    enum Packing: CaseIterable, Sendable {
        case withinTheLimit, beyondTheLimit, outOfTheFolder
    }

    @Test(arguments: Packing.allCases) func filesFromAGuestArriveOnlyInTheFolderAndWithinTheLimit(_ packing: Packing) async throws {
        let scratch = FileManager.default.temporaryDirectory.appending(path: "swiftvm-copy-\(UUID())")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let guest = scratch.appending(path: "guest")
        let mac = scratch.appending(path: "mac/copy")
        try FileManager.default.createDirectory(at: guest.appending(path: "Folder"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mac, withIntermediateDirectories: true)
        let large = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0) })
        try large.write(to: guest.appending(path: "Folder/large.bin"))
        try Data("notes".utf8).write(to: guest.appending(path: "notes.txt"))

        var descriptors: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0)
        let agent = descriptors[1]
        // The Mac's end may give up on the archive while the agent's still writes it: the writes fail.
        var on: Int32 = 1
        #expect(setsockopt(agent, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0)
        // An archive that would put its files beside the folder names them with `../`.
        let arguments = (packing == .outOfTheFolder ? ["-P", "-s", ",^\\./,../,"] : []) + ["-cf", "-", "./Folder", "./notes.txt"]
        // The agent's end, on a thread of its own: the guest's tar packs the files, and the job ends as it does.
        Thread.detachNewThread {
            let tar = Process()
            tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            tar.currentDirectoryURL = guest
            tar.arguments = arguments
            let output = Pipe()
            tar.standardOutput = output
            try? tar.run()
            while let chunk = try? output.fileHandleForReading.read(upToCount: 65536), !chunk.isEmpty {
                JobFrame.write(.output, chunk, to: agent)
            }
            tar.waitUntilExit()
            JobFrame.write(.end, JobFrame.end(JobEnd(status: tar.terminationStatus)).payload, to: agent)
            close(agent)
        }
        let connection = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)

        if packing == .withinTheLimit {
            let receivedBytes = Mutex<UInt64>(0)
            try await GuestFileCopy.receive(over: connection, into: mac, limit: 1_000_000) { bytes in
                receivedBytes.withLock { $0 = max($0, bytes) }
            }
            #expect(receivedBytes.withLock { $0 } >= 300_000)
            #expect(try Data(contentsOf: mac.appending(path: "Folder/large.bin")) == large)
            #expect(try Data(contentsOf: mac.appending(path: "notes.txt")) == Data("notes".utf8))
        } else {
            await #expect(throws: GuestJobError.self) {
                try await GuestFileCopy.receive(over: connection, into: mac, limit: packing == .beyondTheLimit ? 100_000 : 1_000_000)
            }
            #expect(!FileManager.default.fileExists(atPath: scratch.appending(path: "mac/notes.txt").path))
        }
    }

    struct Place: Sendable, CustomTestStringConvertible {
        var path: String
        var family: GuestFamily
        var folder: String?
        var name: String?

        var testDescription: String { path }
    }

    @Test(arguments: [
        Place(path: "/home/username/Desktop/notes.txt", family: .linux, folder: "/home/username/Desktop", name: "notes.txt"),
        Place(path: "/notes.txt", family: .macOS, folder: "/", name: "notes.txt"),
        Place(path: #"C:\Users\username\Desktop\Folder"#, family: .windows, folder: #"C:\Users\username\Desktop"#, name: "Folder"),
        Place(path: #"C:\notes.txt"#, family: .windows, folder: #"C:\"#, name: "notes.txt"),
        Place(path: #"\\server\share\notes.txt"#, family: .windows, folder: #"\\server\share"#, name: "notes.txt"),
        // Nothing but the full path of something in a folder: a path from the guest leads nowhere else.
        Place(path: "notes.txt", family: .linux),
        Place(path: "Desktop/notes.txt", family: .macOS),
        Place(path: "/home/username/..", family: .linux),
        Place(path: "/home/username/", family: .linux),
        Place(path: "/", family: .macOS),
        Place(path: #"C:notes.txt"#, family: .windows),
        Place(path: #"Desktop\notes.txt"#, family: .windows),
        Place(path: #"C:\Users\.."#, family: .windows),
        Place(path: #"C:\Users\username\Desktop\notes.txt"#, family: .linux),
    ])
    func aGuestsPathIsTakenApartIntoItsFolderAndName(_ place: Place) {
        let found = GuestFileCopy.place(of: place.path, on: place.family)
        #expect(found?.folder == place.folder)
        #expect(found?.name == place.name)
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
