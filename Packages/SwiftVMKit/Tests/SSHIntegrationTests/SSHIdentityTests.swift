import Darwin
import Foundation
import Testing
@testable import SSHIntegration
import VMCore

@Suite struct SSHIdentityTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: "swiftvm identities \(UUID())")

    // ssh-keygen reads and writes pipes. Concurrent creators must not occupy the cooperative pool.
    private func onThread<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            Thread.detachNewThread { continuation.resume(with: Result(catching: operation)) }
        }
    }

    private func pair(in name: String) async throws -> SSHKeyManager.KeyPair {
        let manager = SSHKeyManager(sshDirectory: root.appending(path: name))
        return try await onThread { try manager.preferredKeyPair() }
    }

    private func select(_ privateKey: URL) async throws -> SSHKeyManager.KeyPair {
        try await onThread { try SSHKeyManager.selectedKeyPair(at: privateKey) }
    }

    private func managed(in directory: URL) async throws -> SSHKeyManager.KeyPair {
        try await onThread { try SSHKeyManager.managedKeyPair(in: directory) }
    }

    @Test func explicitSelectionValidatesThePairWithoutSelectingAnotherKey() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let personal = try await pair(in: "personal")
        let chosen = try await pair(in: "chosen")
        let privateKey = URL(fileURLWithPath: chosen.privateKeyPath)
        let selected = try await select(privateKey)
        #expect(selected.privateKeyPath == chosen.privateKeyPath)
        #expect(selected.publicKey == chosen.publicKey.split(separator: " ").prefix(2).joined(separator: " "))
        #expect(selected.publicKey != personal.publicKey)
        try personal.publicKey.write(toFile: chosen.privateKeyPath + ".pub", atomically: true, encoding: .utf8)
        await #expect(throws: SSHKeyManager.IdentityProblem.mismatchedPair) { try await select(privateKey) }
        #expect(try await pair(in: "personal") == personal)
    }

    @Test func aMissingDirectoryCannotBeSkippedToSelectAnotherKey() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let other = try await pair(in: "other")
        let key = URL(fileURLWithPath: other.privateKeyPath)
        let path = key.deletingLastPathComponent().path + "/missing/../" + key.lastPathComponent
        await #expect(throws: SSHKeyManager.IdentityProblem.missingPair) {
            try await select(URL(fileURLWithPath: path, isDirectory: false))
        }
    }

    @Test(.timeLimit(.minutes(1))) func encryptedSelectionFailsWithoutPromptingOrFallingBack() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await pair(in: "personal")
        let key = root.appending(path: "encrypted")
        _ = try await onThread {
            try ProcessRunner.run("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "password", "-f", key.path])
        }
        await #expect(throws: SSHKeyManager.IdentityProblem.unusableKey) { try await select(key) }
    }

    @Test(arguments: ["mode", "private-link", "public-link", "hard-link"])
    func unsafeFilesAreRefused(_ kind: String) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let chosen = try await pair(in: "chosen")
        let privateKey = URL(fileURLWithPath: chosen.privateKeyPath)
        let publicKey = URL(fileURLWithPath: chosen.privateKeyPath + ".pub")
        switch kind {
        case "mode": try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: privateKey.path)
        case "private-link", "public-link":
            let file = kind == "private-link" ? privateKey : publicKey
            let moved = file.appendingPathExtension("moved")
            try FileManager.default.moveItem(at: file, to: moved)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: moved)
        default:
            try #require(link(privateKey.path, root.appending(path: "another-name").path) == 0)
        }
        await #expect(throws: SSHKeyManager.IdentityProblem.unsafeFile) { try await select(privateKey) }
    }

    @Test(arguments: ["/", "//", "/./", "/.//./"])
    func aLinkedKeyFolderIsRefusedEvenWithRedundantSeparators(_ separator: String) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let pair = try await pair(in: "keys")
        let key = URL(fileURLWithPath: pair.privateKeyPath)
        let link = root.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: key.deletingLastPathComponent())
        let path = link.path + separator + key.lastPathComponent
        await #expect(throws: SSHKeyManager.IdentityProblem.unsafeFile) {
            try await select(URL(fileURLWithPath: path, isDirectory: false))
        }
    }

    @Test func aPublicKeyUsesOpenSSHFieldSeparators() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let pair = try await pair(in: "keys")
        let key = URL(fileURLWithPath: pair.privateKeyPath)
        let fields = pair.publicKey.split(separator: " ").prefix(2)
        let path = key.path + ".pub"
        let canonical = fields.joined(separator: " ")
        for suffix in ["\u{00a0}invalid", "\u{00a0}\n", "\n" + canonical] {
            try (canonical + suffix).write(toFile: path, atomically: true, encoding: .utf8)
            await #expect(throws: SSHKeyManager.IdentityProblem.mismatchedPair) { try await select(key) }
        }
        try (fields.joined(separator: "\t") + "\r\n").write(toFile: path, atomically: true, encoding: .utf8)
        #expect(try await select(key).publicKey == canonical)
    }

    @Test(arguments: ["private", "public", "directory"])
    func accessListsCannotExposeOrReplaceKeys(_ target: String) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let chosen = try await pair(in: "chosen")
        let key = URL(fileURLWithPath: chosen.privateKeyPath)
        let path = switch target {
        case "private": key.path
        case "public": key.path + ".pub"
        default: key.deletingLastPathComponent().path
        }
        let permission = target == "private" ? "read" : "write"
        let acl = try #require(acl_from_text("!#acl 1\ngroup::everyone::allow:\(permission)\n"))
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        try #require(acl_set_file(path, ACL_TYPE_EXTENDED, acl) == 0)
        await #expect(throws: SSHKeyManager.IdentityProblem.unsafeFile) { try await select(key) }
    }

    @Test func managedCreationRefusesInheritedReadAccess() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let acl = try #require(acl_from_text("!#acl 1\ngroup::everyone::allow,file_inherit,directory_inherit:read\n"))
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        try #require(acl_set_file(root.path, ACL_TYPE_EXTENDED, acl) == 0)
        let destination = root.appending(path: "SSH Identity")
        await #expect(throws: SSHKeyManager.IdentityProblem.creationFailed) { try await managed(in: destination) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test func concurrentManagedCreationPublishesOnePairAndReusesIt() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let personal = try await pair(in: "personal")
        let personalBytes = try Data(contentsOf: URL(fileURLWithPath: personal.privateKeyPath))
        let destination = root.appending(path: "SSH Identity")
        let results = try await withThrowingTaskGroup(of: SSHKeyManager.KeyPair.self) { group in
            for _ in 0..<4 { group.addTask { try await managed(in: destination) } }
            var pairs: [SSHKeyManager.KeyPair] = []
            for try await pair in group { pairs.append(pair) }
            return pairs
        }
        let first = try #require(results.first)
        #expect(results.count == 4 && results.allSatisfy { $0 == first })
        #expect(try await managed(in: destination) == first)
        #expect(first.privateKeyPath.hasPrefix(destination.path + "/"))
        let unchanged = try Data(contentsOf: URL(fileURLWithPath: personal.privateKeyPath)) == personalBytes
        #expect(unchanged)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["SSH Identity", "personal"])
    }

    @Test func partialManagedIdentitiesArePreservedWithoutRepair() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await pair(in: "personal")
        let destination = root.appending(path: "SSH Identity")
        let first = try await managed(in: destination)
        let bytes = try Data(contentsOf: URL(fileURLWithPath: first.privateKeyPath))
        try FileManager.default.removeItem(atPath: first.privateKeyPath + ".pub")
        await #expect(throws: SSHKeyManager.IdentityProblem.missingPair) { try await managed(in: destination) }
        let unchanged = try Data(contentsOf: URL(fileURLWithPath: first.privateKeyPath)) == bytes
        #expect(unchanged)
        #expect(!FileManager.default.fileExists(atPath: first.privateKeyPath + ".pub"))
    }

    @Test(arguments: ["\n", "'", "\"", "\\", "%", "$", "#", "#\u{FE0F}"])
    func pathsThatSSHWouldParseOrExpandAreRefused(_ character: String) async {
        await #expect(throws: SSHKeyManager.IdentityProblem.unsafePath) {
            try await select(root.appending(path: "key" + character))
        }
    }
}
