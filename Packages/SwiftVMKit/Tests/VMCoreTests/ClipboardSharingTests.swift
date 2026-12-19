import Foundation
import GuestChannel
import SwiftVMProtocol
import Testing
@testable import VMCore

@MainActor
@Suite struct ClipboardSharingTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: "swiftvm-clipboard-\(UUID())")
    private let provider = FakeProvider()

    private final class TestClipboard: Clipboard {
        private var count = 0
        var contents: String? = "synthetic host text"
        private(set) var files: [URL]?
        private(set) var looks = 0
        var reads = 0
        var changeCount: Int {
            looks += 1
            return count
        }
        var text: String? {
            reads += 1
            return contents
        }
        func setText(_ text: String) { copy(text) }
        func setFiles(_ files: [URL]) { copy(files, names: nil) }
        func copy(_ text: String?) {
            contents = text
            files = nil
            count += 1
        }
        /// Files, with their names as text, as Finder copies them.
        func copy(_ files: [URL], names: String?) {
            contents = names
            self.files = files
            count += 1
        }
        func waitForLook(after previousLooks: Int) async throws -> Bool {
            let deadline = ContinuousClock.now + .seconds(2)
            while looks == previousLooks {
                guard ContinuousClock.now < deadline else { return false }
                try await Task.sleep(for: .milliseconds(10))
            }
            return true
        }
    }

    /// Copies nothing: says what it was asked to copy, and makes a file for each path in a guest.
    private final class TestCopier: ClipboardFileCopier {
        private(set) var copiesIn: [(files: [URL], machine: UUID, copy: String)] = []
        private(set) var copiesOut: [[String]] = []
        /// Keeps each copy into a guest waiting until it is false again.
        var holdsCopiesIn = false
        /// Keeps each copy out of a guest waiting until it is false again.
        var holdsCopiesOut = false
        /// Fails each copy out of a guest, as one that is too large does.
        var failsCopiesOut = false

        func copy(_ files: [URL], into machine: VirtualMachine, as copy: String) async throws {
            copiesIn.append((files, machine.id, copy))
            while holdsCopiesIn {
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        func copy(_ paths: [String], outOf machine: VirtualMachine, into folder: URL, limit: Int) async throws -> [URL] {
            copiesOut.append(paths)
            while holdsCopiesOut {
                try await Task.sleep(for: .milliseconds(10))
            }
            if failsCopiesOut { throw GuestJobError.refused("Too large.") }
            return try paths.map { path in
                let file = folder.appending(path: URL(fileURLWithPath: path).lastPathComponent)
                try Data(path.utf8).write(to: file)
                return file
            }
        }
    }

    @Test(arguments: [true, false]) func filesCopiedOnTheMacGoToTheGuestsThatTakeThem(fitTheLimit: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let takesFiles = try await startMachine()
        let takesText = try await startMachine(using: FakeProvider())
        let clipboard = TestClipboard()
        let copier = TestCopier()
        let sharing = ClipboardSharing(
            clipboard: clipboard, staging: directory.appending(path: "Staging"), lookInterval: .milliseconds(10), copier: copier,
            largestCopy: fitTheLimit ? 1000 : 10
        )
        let filesPeer = try await connectAgent(to: takesFiles, features: [GuestFeature.clipboard, GuestFeature.clipboardFiles])
        let textPeer = try await connectAgent(to: takesText)
        defer {
            for machine in [takesFiles, takesText] {
                machine.agent.stop()
                sharing.update(machine)
            }
        }
        sharing.update(takesFiles)
        sharing.update(takesText)
        try #require(try await clipboardText(from: filesPeer) == clipboard.contents)
        try #require(try await clipboardText(from: textPeer) == clipboard.contents)

        let report = directory.appending(path: "report.txt")
        let folder = directory.appending(path: "Folder", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("eleven byte".utf8).write(to: report)
        clipboard.copy([report, folder], names: "report.txt\rFolder")

        #expect(try await clipboardText(from: textPeer) == "report.txt\rFolder")
        let message = try await clipboardMessage(from: filesPeer)
        if fitTheLimit {
            let delivered = try #require(copier.copiesIn.first)
            #expect(copier.copiesIn.count == 1)
            #expect(delivered.files == [report, folder])
            #expect(delivered.machine == takesFiles.id)
            #expect(message == .clipboardFiles(copy: delivered.copy, items: [
                DroppedItem(name: "report.txt", isFolder: false), DroppedItem(name: "Folder", isFolder: true),
            ]))
        } else {
            #expect(copier.copiesIn.isEmpty)
            #expect(message == .clipboard(text: "report.txt\rFolder"))
        }
    }

    @Test func filesCopiedInAGuestComeToTheMacAndTheOtherGuests() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try await startMachine()
        let other = try await startMachine(using: FakeProvider())
        let clipboard = TestClipboard()
        let copier = TestCopier()
        let staging = directory.appending(path: "Staging")
        let sharing = ClipboardSharing(clipboard: clipboard, staging: staging, lookInterval: .milliseconds(10), copier: copier)
        let features = [GuestFeature.clipboard, GuestFeature.clipboardFiles]
        let sourcePeer = try await connectAgent(to: source, features: features)
        let otherPeer = try await connectAgent(to: other, features: features)
        defer {
            for machine in [source, other] {
                machine.agent.stop()
                sharing.update(machine)
            }
        }
        sharing.update(source)
        sharing.update(other)
        try #require(try await clipboardText(from: sourcePeer) == clipboard.contents)
        try #require(try await clipboardText(from: otherPeer) == clipboard.contents)

        sharing.guest(source, didCopyFiles: ["/home/username/Desktop/notes.txt"])
        try #require(try await eventually { clipboard.files != nil })
        let files = try #require(clipboard.files)
        #expect(files.map(\.lastPathComponent) == ["notes.txt"])
        #expect(try String(contentsOf: files[0], encoding: .utf8) == "/home/username/Desktop/notes.txt")
        let message = try await clipboardMessage(from: otherPeer)
        let copy = try #require(copier.copiesIn.first)
        #expect(copier.copiesIn.count == 1)
        #expect(copy.files == files)
        #expect(message == .clipboardFiles(copy: copy.copy, items: [DroppedItem(name: "notes.txt", isFolder: false)]))
        // The guest they came from has them already.
        #expect(try await clipboardMessage(from: sourcePeer, timeout: .milliseconds(50)) == nil)

        // The files of the copy before go once the next have come.
        sharing.guest(other, didCopyFiles: ["/Users/username/Desktop/later.txt"])
        try #require(try await eventually { clipboard.files != nil && clipboard.files != files })
        #expect(try await eventually { try FileManager.default.contentsOfDirectory(atPath: staging.path).count == 1 })
        #expect(!FileManager.default.fileExists(atPath: files[0].path))
    }

    @Test func filesThatCantComeFromAGuestComeAsTheirPaths() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try await startMachine()
        let other = try await startMachine(using: FakeProvider())
        let clipboard = TestClipboard()
        let copier = TestCopier()
        copier.failsCopiesOut = true
        let staging = directory.appending(path: "Staging")
        let sharing = ClipboardSharing(clipboard: clipboard, staging: staging, lookInterval: .milliseconds(10), copier: copier)
        let sourcePeer = try await connectAgent(to: source, features: [GuestFeature.clipboard, GuestFeature.clipboardFiles])
        let otherPeer = try await connectAgent(to: other)
        defer {
            for machine in [source, other] {
                machine.agent.stop()
                sharing.update(machine)
            }
        }
        sharing.update(source)
        sharing.update(other)
        try #require(try await clipboardText(from: sourcePeer) == clipboard.contents)
        try #require(try await clipboardText(from: otherPeer) == clipboard.contents)

        sharing.guest(source, didCopyFiles: ["/home/username/big.iso", "/home/username/notes.txt"])
        #expect(try await clipboardText(from: otherPeer) == "/home/username/big.iso\n/home/username/notes.txt")
        #expect(clipboard.contents == "/home/username/big.iso\n/home/username/notes.txt")
        #expect(clipboard.files == nil)
        // The guest keeps the files it copied.
        #expect(try await clipboardMessage(from: sourcePeer, timeout: .milliseconds(50)) == nil)
        #expect(try await eventually { try FileManager.default.contentsOfDirectory(atPath: staging.path).isEmpty })
    }

    @Test func aCopyIntoAGuestThatWentAwayIsMadeAgainWhenItComesBack() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await startMachine()
        let clipboard = TestClipboard()
        let copier = TestCopier()
        let sharing = ClipboardSharing(
            clipboard: clipboard, staging: directory.appending(path: "Staging"), lookInterval: .milliseconds(10), copier: copier
        )
        let features = [GuestFeature.clipboard, GuestFeature.clipboardFiles]
        let peer = try await connectAgent(to: machine, features: features)
        defer {
            machine.agent.stop()
            sharing.update(machine)
        }
        sharing.update(machine)
        try #require(try await clipboardText(from: peer) == clipboard.contents)
        let report = try makeReport()

        copier.holdsCopiesIn = true
        clipboard.copy([report], names: "report.txt")
        try #require(try await eventually { copier.copiesIn.count == 1 })
        machine.agent.stop()
        sharing.update(machine)
        copier.holdsCopiesIn = false

        let reconnected = try await connectAgent(to: machine, features: features)
        sharing.update(machine)
        let message = try await clipboardMessage(from: reconnected)
        #expect(copier.copiesIn.count == 2)
        let copy = try #require(copier.copiesIn.last?.copy)
        #expect(message == .clipboardFiles(copy: copy, items: [DroppedItem(name: "report.txt", isFolder: false)]))
    }

    @Test func someoneWhoLogsInToAGuestGetsTheFilesItHadAlready() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await startMachine()
        let clipboard = TestClipboard()
        let copier = TestCopier()
        let sharing = ClipboardSharing(
            clipboard: clipboard, staging: directory.appending(path: "Staging"), lookInterval: .milliseconds(10), copier: copier
        )
        let peer = try await connectAgent(to: machine, features: [GuestFeature.clipboard, GuestFeature.clipboardFiles])
        defer {
            machine.agent.stop()
            sharing.update(machine)
        }
        sharing.update(machine)
        try #require(try await clipboardText(from: peer) == clipboard.contents)
        clipboard.copy([try makeReport()], names: "report.txt")
        guard case .clipboardFiles = try await clipboardMessage(from: peer) else {
            Issue.record("The files didn't arrive")
            return
        }

        sharing.guestWantsClipboard(machine)
        let message = try await clipboardMessage(from: peer)
        #expect(copier.copiesIn.count == 2)
        let copy = try #require(copier.copiesIn.last?.copy)
        #expect(message == .clipboardFiles(copy: copy, items: [DroppedItem(name: "report.txt", isFolder: false)]))
    }

    @Test func aGuestThatReportsWhatItCopiedBeforeGetsTheFilesCopiedOnTheMacSince() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await startMachine()
        let clipboard = TestClipboard()
        let copier = TestCopier()
        // No look of its own: only the guest's report tells the Mac's copy is news to it.
        let sharing = ClipboardSharing(
            clipboard: clipboard, staging: directory.appending(path: "Staging"), lookInterval: .seconds(3600), copier: copier
        )
        let peer = try await connectAgent(to: machine, features: [GuestFeature.clipboard, GuestFeature.clipboardFiles])
        defer {
            machine.agent.stop()
            sharing.update(machine)
        }
        sharing.update(machine)
        try #require(try await clipboardText(from: peer) == clipboard.contents)
        let report = try makeReport()

        clipboard.copy([report], names: "report.txt")
        sharing.guest(machine, didCopy: "copied before a pause")
        let message = try await clipboardMessage(from: peer)
        let copy = try #require(copier.copiesIn.last?.copy)
        #expect(message == .clipboardFiles(copy: copy, items: [DroppedItem(name: "report.txt", isFolder: false)]))
        #expect(clipboard.files == [report])
    }

    @Test func filesFromAGuestThatStoppedSharingMeanwhileDontCome() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await startMachine()
        let clipboard = TestClipboard()
        let copier = TestCopier()
        let sharing = ClipboardSharing(
            clipboard: clipboard, staging: directory.appending(path: "Staging"), lookInterval: .milliseconds(10), copier: copier
        )
        let features = [GuestFeature.clipboard, GuestFeature.clipboardFiles]
        let peer = try await connectAgent(to: machine, features: features)
        defer {
            machine.agent.stop()
            sharing.update(machine)
        }
        sharing.update(machine)
        try #require(try await clipboardText(from: peer) == clipboard.contents)

        copier.holdsCopiesOut = true
        sharing.guest(machine, didCopyFiles: ["/Users/username/Desktop/notes.txt"])
        try #require(try await eventually { copier.copiesOut.count == 1 })
        machine.agent.stop()
        sharing.update(machine)
        _ = try await connectAgent(to: machine, features: features)
        sharing.update(machine)
        let count = clipboard.changeCount
        copier.holdsCopiesOut = false

        try await Task.sleep(for: .milliseconds(100))
        #expect(clipboard.changeCount == count)
        #expect(clipboard.files == nil)
    }

    /// A file of the Mac's to copy.
    private func makeReport() throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let report = directory.appending(path: "report.txt")
        try Data("report".utf8).write(to: report)
        return report
    }

    @Test func aMacCopyMadeWhileAGuestsFilesAreComingWins() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await startMachine()
        let clipboard = TestClipboard()
        let copier = TestCopier()
        let staging = directory.appending(path: "Staging")
        let sharing = ClipboardSharing(clipboard: clipboard, staging: staging, lookInterval: .milliseconds(10), copier: copier)
        let peer = try await connectAgent(to: machine, features: [GuestFeature.clipboard, GuestFeature.clipboardFiles])
        defer {
            machine.agent.stop()
            sharing.update(machine)
        }
        sharing.update(machine)
        try #require(try await clipboardText(from: peer) == clipboard.contents)

        copier.holdsCopiesOut = true
        sharing.guest(machine, didCopyFiles: [#"C:\Users\username\Desktop\big.iso"#])
        try #require(try await eventually { copier.copiesOut == [[#"C:\Users\username\Desktop\big.iso"#]] })
        clipboard.setText("newer on the Mac")
        #expect(try await clipboardText(from: peer) == "newer on the Mac")
        copier.holdsCopiesOut = false

        // What had come of the files is deleted, and the Mac's copy stays.
        #expect(try await eventually { try FileManager.default.contentsOfDirectory(atPath: staging.path).isEmpty })
        #expect(clipboard.files == nil)
        #expect(clipboard.contents == "newer on the Mac")
    }

    @Test func anAcceleratedLinuxGuestOnlySharesWhileEnabled() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await startMachine(family: .linux, engine: .qemu, sharesClipboard: false)
        let clipboard = TestClipboard()
        let sharing = ClipboardSharing(clipboard: clipboard, lookInterval: .milliseconds(10))
        let peer = try await connectAgent(to: machine)
        defer {
            machine.agent.stop()
            sharing.update(machine)
        }
        sharing.update(machine)
        sharing.guestWantsClipboard(machine)
        sharing.guest(machine, didCopy: "not opted in")
        #expect(!sharing.isWatching)
        #expect(clipboard.reads == 0)
        #expect(clipboard.contents == "synthetic host text")

        try machine.updateConfiguration { $0.clipboard.isShared = true }
        sharing.update(machine)
        #expect(sharing.isWatching)
        #expect(try await clipboardText(from: peer) == "synthetic host text")
        sharing.guest(machine, didCopy: "synthetic guest text")
        #expect(clipboard.contents == "synthetic guest text")
        let changes = clipboard.changeCount
        sharing.guest(machine, didCopy: "synthetic guest text")
        #expect(clipboard.changeCount == changes)

        try machine.updateConfiguration { $0.clipboard.isShared = false }
        sharing.update(machine)
        let reads = clipboard.reads
        clipboard.setText("private after disabling")
        sharing.guestWantsClipboard(machine)
        sharing.guest(machine, didCopy: "late guest message")
        #expect(try await clipboardText(from: peer, timeout: .milliseconds(50)) == nil)
        #expect(!sharing.isWatching)
        #expect(clipboard.reads == reads)
        #expect(clipboard.contents == "private after disabling")
    }

    @Test func turningSharingBackOnSendsTheCurrentTextAgain() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await startMachine()
        let clipboard = TestClipboard()
        let sharing = ClipboardSharing(clipboard: clipboard)
        defer {
            machine.agent.stop()
            sharing.update(machine)
        }
        let peer = try await connectAgent(to: machine)
        sharing.update(machine)
        try #require(try await clipboardText(from: peer) == clipboard.contents)

        // The guest may replace its clipboard while it isn't shared, even when the Mac's is unchanged.
        try machine.updateConfiguration { $0.clipboard.isShared = false }
        sharing.update(machine)
        sharing.guest(machine, didCopy: "guest-only text")
        #expect(clipboard.contents == "synthetic host text")
        try machine.updateConfiguration { $0.clipboard.isShared = true }
        sharing.update(machine)
        #expect(try await clipboardText(from: peer) == "synthetic host text")
    }

    enum Resumption: CaseIterable {
        case resume, resumeWithGuestReport, resumeBeforePoll, resumeAfterImage
        case restore, restoreWithRepeatedText, restoreBeforePoll

        var waitsForPoll: Bool { self != .resumeBeforePoll && self != .restoreBeforePoll }
    }

    @Test(arguments: Resumption.allCases) func aPausedMachineGetsTheLatestClipboardOnResume(_ resumption: Resumption) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await startMachine()
        let clipboard = TestClipboard()
        let sharing = ClipboardSharing(clipboard: clipboard, lookInterval: resumption.waitsForPoll ? .milliseconds(10) : .seconds(30))
        defer {
            machine.agent.stop()
            sharing.update(machine)
        }
        let peer = try await connectAgent(to: machine)
        sharing.update(machine)
        let initial = try #require(clipboard.contents)
        try #require(try await clipboardText(from: peer) == initial)

        await machine.pause()
        try #require(machine.state == .paused)
        let latest = resumption == .restoreWithRepeatedText || resumption == .restoreBeforePoll ? initial : "copied while paused"
        let looks = clipboard.looks
        clipboard.setText(latest)
        if resumption.waitsForPoll {
            try #require(try await clipboard.waitForLook(after: looks))
            // A paused guest can't take anything in. Queuing this on its socket before suspend loses it.
            #expect(try await clipboardText(from: peer, timeout: .milliseconds(50)) == nil)
        }

        switch resumption {
        case .restore, .restoreWithRepeatedText, .restoreBeforePoll:
            await machine.suspend()
            try #require(machine.state == .suspended)
            sharing.update(machine)
            await machine.start()
            let resumed = try await connectAgent(to: machine)
            sharing.update(machine)
            #expect(try await clipboardText(from: resumed) == latest)
        case .resume, .resumeWithGuestReport, .resumeBeforePoll:
            await machine.resume()
            if resumption != .resume {
                // The guest's first poll can report a copy made before the pause.
                sharing.guest(machine, didCopy: "copied before the pause")
                #expect(clipboard.contents == latest)
            }
            #expect(try await clipboardText(from: peer) == latest)
        case .resumeAfterImage:
            // The latest host copy is no longer text, so there's nothing to send on resume.
            clipboard.copy(nil)
            await machine.resume()
            sharing.guest(machine, didCopy: "copied after resume")
            #expect(clipboard.contents == "copied after resume")
            #expect(try await clipboardText(from: peer, timeout: .milliseconds(50)) == nil)
        }
    }

    @Test(arguments: [false, true]) func reconnectingDoesNotReplaceTheGuestClipboardWhenTheMacHasNotCopied(anotherGuestCopiesSameText: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await startMachine()
        let clipboard = TestClipboard()
        let sharing = ClipboardSharing(clipboard: clipboard)
        defer {
            machine.agent.stop()
            sharing.update(machine)
        }
        let peer = try await connectAgent(to: machine)
        sharing.update(machine)
        let initial = try #require(clipboard.contents)
        try #require(try await clipboardText(from: peer) == initial)

        if anotherGuestCopiesSameText {
            let other = try await startMachine(using: FakeProvider())
            let otherPeer = try await connectAgent(to: other)
            defer {
                other.agent.stop()
                sharing.update(other)
            }
            sharing.update(other)
            try #require(try await clipboardText(from: otherPeer) == initial)
            await machine.pause()
            try #require(machine.state == .paused)
            let count = clipboard.changeCount
            sharing.guest(other, didCopy: initial)
            #expect(clipboard.changeCount == count)
        }

        machine.agent.stop()
        sharing.update(machine)
        if anotherGuestCopiesSameText { await machine.resume() }
        let reconnected = try await connectAgent(to: machine)
        sharing.update(machine)
        #expect(try await clipboardText(from: reconnected, timeout: .milliseconds(150)) == nil)
    }

    private func startMachine(
        family: GuestFamily = .macOS, engine: VMEngineKind = .virtualization, sharesClipboard: Bool = true,
        using provider: FakeProvider? = nil
    ) async throws -> VirtualMachine {
        let configuration = VMConfiguration(
            name: "Clipboard", os: GuestOS(family: family), engine: engine,
            cpuCount: 2, memorySize: 2 << 30, disks: [],
            clipboard: ClipboardConfiguration(isShared: sharesClipboard)
        )
        let bundle = try VMBundle.create(at: directory.appending(path: "\(UUID()).swiftvm"), configuration: configuration)
        if family == .macOS { try Data("aux".utf8).write(to: bundle.auxiliaryStorageURL) }
        let machine = try VirtualMachine(bundle: bundle)
        machine.backendProvider = provider ?? self.provider
        machine.isHostLocked = { false }
        await machine.start()
        try #require(machine.state == .running)
        return machine
    }

    private func connectAgent(to machine: VirtualMachine, features: [String] = [GuestFeature.clipboard]) async throws -> FileHandle {
        var descriptors: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0)
        let app = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
        let peer = FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
        try #require(fcntl(peer.fileDescriptor, F_SETFL, O_NONBLOCK) == 0)
        let hello = AgentMessage.hello(AgentHello(agent: "test", features: features))
        try peer.write(contentsOf: GuestMessageCoding.line(for: hello))
        machine.agent.start { app }
        try #require(await machine.agent.waitUntilConnected(timeout: .seconds(5)))
        return peer
    }

    /// Waits a while for `condition` to hold, and says whether it did.
    private func eventually(_ condition: () throws -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(2)
        while try !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    private func clipboardText(from peer: FileHandle, timeout: Duration = .seconds(2)) async throws -> String? {
        guard case .clipboard(let text) = try await clipboardMessage(from: peer, timeout: timeout) else { return nil }
        return text
    }

    /// Reads the next clipboard message without blocking the main actor on the guest's end of the line.
    private func clipboardMessage(from peer: FileHandle, timeout: Duration = .seconds(2)) async throws -> HostMessage? {
        let deadline = ContinuousClock.now + timeout
        var framer = GuestMessageFramer()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while ContinuousClock.now < deadline {
            let count = read(peer.fileDescriptor, &buffer, buffer.count)
            if count > 0 {
                for line in try framer.receive(Data(buffer.prefix(count))) {
                    switch GuestMessageCoding.message(HostMessage.self, from: line) {
                    case let message?:
                        switch message {
                        case .clipboard, .clipboardFiles: return message
                        default: break
                        }
                    case nil: break
                    }
                }
            } else if count == 0 {
                return nil
            } else {
                let error = errno
                guard error == EAGAIN || error == EINTR else { throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO) }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        return nil
    }
}
