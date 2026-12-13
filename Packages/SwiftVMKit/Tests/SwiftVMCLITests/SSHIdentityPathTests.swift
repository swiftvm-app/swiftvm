import Foundation
import Testing
@testable import SwiftVMCLI

@Suite struct SSHIdentityPathTests {
    @Test func aRelativePathSelectsTheSameFileAsTheCaller() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: "swiftvm keys \(UUID())", directoryHint: .isDirectory)
        defer { try? files.removeItem(at: root) }
        let build = root.appending(path: "keys/build")
        try files.createDirectory(at: build, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: root.appending(path: "alias"), withDestinationURL: build)
        try Data("other".utf8).write(to: root.appending(path: "key"))
        try Data("chosen".utf8).write(to: root.appending(path: "keys/key"))

        let selected = sshIdentityPath("alias/../key", relativeTo: root)
        #expect(try String(contentsOfFile: selected, encoding: .utf8) == "chosen")
        let missing = sshIdentityPath("missing/../key", relativeTo: root)
        #expect(!files.fileExists(atPath: missing))
    }
}
