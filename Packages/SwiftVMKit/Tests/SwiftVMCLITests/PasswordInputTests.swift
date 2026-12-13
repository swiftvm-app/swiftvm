import Foundation
import Testing
@testable import SwiftVMCLI

@Suite struct PasswordInputTests {
    private func read(_ input: Data) throws -> String {
        let file = try #require(tmpfile())
        defer { fclose(file) }
        let handle = FileHandle(fileDescriptor: fileno(file), closeOnDealloc: false)
        try handle.write(contentsOf: input)
        try handle.seek(toOffset: 0)
        return try PasswordInput.read(from: handle.fileDescriptor)
    }

    @Test func aTerminalIsRejectedBeforeReading() throws {
        var master: Int32 = -1
        var terminal: Int32 = -1
        try #require(openpty(&master, &terminal, nil, nil, nil) == 0)
        defer { close(master); close(terminal) }
        // A regression must fail rather than wait for someone to type.
        try #require(fcntl(terminal, F_SETFL, O_NONBLOCK) == 0)
        #expect(throws: PasswordInput.Problem.terminal) { try PasswordInput.read(from: terminal) }
    }

    @Test(arguments: ["", "\n", "\r\n"])
    func onlyOneOptionalLineEndingIsRemoved(ending: String) throws {
        let password = "  quotes'\"\t🔑  "
        #expect(try read(Data((password + ending).utf8)) == password)
    }

    @Test func partialReadsAndASplitUTF8CharacterAreNotTruncated() throws {
        // The key's first byte is the last byte in the reader's 1024-byte buffer.
        let password = String(repeating: "a", count: 1023) + "🔑 "
        #expect(try read(Data((password + "\r\n").utf8)) == password)
    }

    @Test func theLimitCountsPasswordBytesRatherThanTheLineEnding() throws {
        let password = String(repeating: "a", count: 4096)
        #expect(try read(Data((password + "\r\n").utf8)) == password)
        #expect(try read(Data(("\u{FEFF}" + "value").utf8)) == "\u{FEFF}value")
    }

    @Test(arguments: [
        Data(), Data("\n".utf8), Data("\r\n".utf8), Data([0xFF]), Data([0xF0, 0x9F]),
        Data("a\0b".utf8), Data("a\nb\n".utf8), Data("a\n\n".utf8), Data("a\r".utf8),
        Data(repeating: 0x61, count: 4097), Data(repeating: 0x61, count: 10_000),
    ])
    func invalidInputIsRejectedWithoutEchoingIt(input: Data) {
        #expect(throws: PasswordInput.Problem.self) { try read(input) }
    }

    @Test(arguments: ["\u{000B}", "\u{000C}", "\u{0085}", "\u{2028}", "\u{2029}"])
    func unicodeLineBreaksAreRejected(_ lineBreak: String) {
        #expect(throws: PasswordInput.Problem.invalidCharacters) { try read(Data(("a" + lineBreak + "b").utf8)) }
    }

    @Test func anUnreadableDescriptorIsNotTreatedAsEOF() {
        #expect(throws: PasswordInput.Problem.unreadable) { try PasswordInput.read(from: .max) }
    }
}
