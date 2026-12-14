import Foundation
import GuestChannel
import Testing
@testable import VMCore

@MainActor
@Suite struct ClipboardSharingTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: "swiftvm-clipboard-\(UUID())")
    private let provider = FakeProvider()

    private final class TestClipboard: Clipboard {
        private var count = 0
        var contents: String? = "synthetic host text"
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
        func copy(_ text: String?) {
            contents = text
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

    @Test func olderAcceleratedLinuxGuestsNeedConsentBeforeSharing() throws {
        for (family, engine) in [("linux", "qemu"), ("linux", "virtualization"), ("windows", "qemu"), ("macOS", "virtualization")] {
            let json = """
            {"id":"7B0C8D56-3A8E-4B43-9C0E-0C5E7B2B8A11","name":"Before sharing",
             "os":{"family":"\(family)"},"engine":"\(engine)","cpuCount":2,"memorySize":2147483648,
             "clipboard":{"isShared":true}}
            """
            var configuration = try JSONDecoder().decode(VMConfiguration.self, from: Data(json.utf8))
            #expect(configuration.clipboard.isShared == (family != "linux" || engine != "qemu"))
            configuration.clipboard.isShared = true
            let saved = try JSONEncoder().encode(configuration)
            #expect(try JSONDecoder().decode(VMConfiguration.self, from: saved).clipboard.isShared)
        }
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

    private func connectAgent(to machine: VirtualMachine) async throws -> FileHandle {
        var descriptors: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0)
        let app = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
        let peer = FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
        try #require(fcntl(peer.fileDescriptor, F_SETFL, O_NONBLOCK) == 0)
        let hello = AgentMessage.hello(AgentHello(agent: "test", features: [GuestFeature.clipboard]))
        try peer.write(contentsOf: GuestMessageCoding.line(for: hello))
        machine.agent.start { app }
        try #require(await machine.agent.waitUntilConnected(timeout: .seconds(5)))
        return peer
    }

    /// Reads the next clipboard message without blocking the main actor on the guest's end of the line.
    private func clipboardText(from peer: FileHandle, timeout: Duration = .seconds(2)) async throws -> String? {
        let deadline = ContinuousClock.now + timeout
        var framer = GuestMessageFramer()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while ContinuousClock.now < deadline {
            let count = read(peer.fileDescriptor, &buffer, buffer.count)
            if count > 0 {
                for line in try framer.receive(Data(buffer.prefix(count))) {
                    if case .clipboard(let text) = GuestMessageCoding.message(HostMessage.self, from: line) { return text }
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
