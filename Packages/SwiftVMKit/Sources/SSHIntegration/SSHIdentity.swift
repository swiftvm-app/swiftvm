import Darwin.membership
import Foundation
import VMCore

extension SSHKeyManager {
    public enum IdentityProblem: Error, LocalizedError, Equatable {
        case unsafePath, unsafeFile, missingPair, mismatchedPair, unusableKey, creationFailed

        public var errorDescription: String? {
            switch self {
            case .unsafePath: "SSH identity paths cannot contain control characters, quotes, backslashes, #, $, or %."
            case .unsafeFile: "The SSH identity must use regular files owned by this user, with no symbolic or multiple links. Its private key must not be accessible to other users, and its folder and public key must not be writable by them."
            case .missingPair: "An explicit SSH identity needs an existing private key and its adjacent .pub file. Partial managed identities are not replaced."
            case .mismatchedPair: "The selected SSH public and private keys do not match. No other identity was selected."
            case .unusableKey: "Explicit SSH selection needs a valid unencrypted key pair for noninteractive provisioning. Encrypted keys are refused even when loaded in an SSH agent."
            case .creationFailed: "The managed SSH identity could not be created safely. Existing key material was not replaced."
            }
        }
    }

    /// Validates an explicit, unencrypted pair without selecting any other key or prompting for a
    /// passphrase. Only the canonical public key leaves the host; the private key is used by its path.
    public static func selectedKeyPair(at privateKey: URL) throws -> KeyPair {
        try requireSafePath(privateKey)
        try requireSafeDirectory(privateKey.deletingLastPathComponent())
        try requireSafeFile(privateKey, isPrivate: true)
        let publicKey = URL(fileURLWithPath: privateKey.path + ".pub")
        try requireSafeFile(publicKey, isPrivate: false)
        let derived: String
        do {
            derived = try ProcessRunner.run("/usr/bin/ssh-keygen", ["-y", "-P", "", "-f", privateKey.path]).standardOutput
        } catch {
            // Tool diagnostics and malformed input are not allowed to echo private key material.
            throw IdentityProblem.unusableKey
        }
        let saved = try String(contentsOf: publicKey, encoding: .utf8)
        guard let savedKey = canonicalPublicKey(saved), let actualKey = canonicalPublicKey(derived),
              savedKey.utf8.elementsEqual(actualKey.utf8) else { throw IdentityProblem.mismatchedPair }
        return KeyPair(publicKey: actualKey, privateKeyPath: privateKey.path)
    }

    /// Creates or reuses a dedicated identity directory, without reading or replacing personal keys.
    /// The complete pair is published together, so another creator never observes our half-written key.
    public static func managedKeyPair(in directory: URL) throws -> KeyPair {
        try requireSafePath(directory)
        let parent = directory.deletingLastPathComponent()
        try requireSafeDirectory(parent)
        let privateKey = directory.appending(path: generatedKeyName)
        var existing = stat()
        if lstat(directory.path, &existing) == 0 {
            try requireSafeDirectory(directory)
            return try selectedKeyPair(at: privateKey)
        }
        guard errno == ENOENT else { throw IdentityProblem.creationFailed }
        let staging = parent.appending(path: ".ssh-identity-\(UUID().uuidString)", directoryHint: .isDirectory)
        guard mkdir(staging.path, 0o700) == 0 else { throw IdentityProblem.creationFailed }
        var published = false
        defer { if !published { try? FileManager.default.removeItem(at: staging) } }
        do {
            // Inherited access must not expose a new key even briefly, before the pair is validated.
            try requireSafeAccess(to: staging, isPrivate: true)
            try generate(at: staging.appending(path: generatedKeyName))
            _ = try selectedKeyPair(at: staging.appending(path: generatedKeyName))
        } catch { throw IdentityProblem.creationFailed }
        if renameatx_np(AT_FDCWD, staging.path, AT_FDCWD, directory.path, UInt32(RENAME_EXCL)) == 0 {
            published = true
        } else if errno != EEXIST {
            throw IdentityProblem.creationFailed
        }
        // A simultaneous creator can win the exclusive rename. Reuse only a complete safe pair.
        try requireSafeDirectory(directory)
        return try selectedKeyPair(at: privateKey)
    }

    private static func requireSafePath(_ url: URL) throws {
        let path = url.path
        let unsafe = CharacterSet.controlCharacters.union(.newlines).union(CharacterSet(charactersIn: "\"'\\%$#"))
        guard url.isFileURL, path.hasPrefix("/"), path.rangeOfCharacter(from: unsafe) == nil else {
            throw IdentityProblem.unsafePath
        }
    }

    private static func requireSafeDirectory(_ url: URL) throws {
        // lstat follows a link in `link/.`. Remove trailing dots but leave `..` for the file system.
        var directory = url
        while directory.lastPathComponent == "." { directory.deleteLastPathComponent() }
        var file = stat()
        guard lstat(directory.path, &file) == 0 else { throw IdentityProblem.missingPair }
        guard file.st_mode & S_IFMT == S_IFDIR, file.st_uid == getuid(), file.st_mode & 0o022 == 0 else {
            throw IdentityProblem.unsafeFile
        }
        try requireSafeAccess(to: directory, isPrivate: false)
    }

    private static func requireSafeFile(_ url: URL, isPrivate: Bool) throws {
        var file = stat()
        guard lstat(url.path, &file) == 0 else { throw IdentityProblem.missingPair }
        guard file.st_mode & S_IFMT == S_IFREG, file.st_uid == getuid(), file.st_nlink == 1,
              file.st_mode & (isPrivate ? 0o077 : 0o022) == 0 else { throw IdentityProblem.unsafeFile }
        try requireSafeAccess(to: url, isPrivate: isPrivate)
    }

    // An access list can grant another user access even when the mode is 0600.
    private static func requireSafeAccess(to url: URL, isPrivate: Bool) throws {
        guard let acl = acl_get_file(url.path, ACL_TYPE_EXTENDED) else {
            if errno == ENOENT { return } // Darwin reports ENOENT for a file with no access list.
            throw IdentityProblem.unsafeFile
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var restricted = ACL_WRITE_DATA.rawValue | ACL_APPEND_DATA.rawValue | ACL_DELETE.rawValue | ACL_DELETE_CHILD.rawValue
            | ACL_WRITE_ATTRIBUTES.rawValue | ACL_WRITE_EXTATTRIBUTES.rawValue | ACL_WRITE_SECURITY.rawValue | ACL_CHANGE_OWNER.rawValue
        if isPrivate { restricted |= ACL_READ_DATA.rawValue | ACL_EXECUTE.rawValue }
        var entry: acl_entry_t?
        var index: Int32 = 0
        while acl_get_entry(acl, index, &entry) == 0 {
            index += 1
            var tag = ACL_UNDEFINED_TAG
            var mask: acl_permset_mask_t = 0
            guard acl_get_tag_type(entry, &tag) == 0, acl_get_permset_mask_np(entry, &mask) == 0 else {
                throw IdentityProblem.unsafeFile
            }
            guard tag == ACL_EXTENDED_ALLOW, mask & UInt64(restricted) != 0 else { continue }
            guard let id = acl_get_qualifier(entry) else { throw IdentityProblem.unsafeFile }
            defer { acl_free(id) }
            var user: id_t = 0
            var kind: Int32 = 0
            guard mbr_uuid_to_id(id.assumingMemoryBound(to: UInt8.self), &user, &kind) == 0,
                  kind == ID_TYPE_UID, user == getuid() else { throw IdentityProblem.unsafeFile }
        }
    }

    private static func canonicalPublicKey(_ text: String) -> String? {
        var line = text
        if line.last == "\n" || line.last == "\r\n" { line.removeLast() }
        guard !line.contains(where: \.isNewline) else { return nil }
        // OpenSSH separates the type, key and optional comment with spaces or tabs.
        let parts = line.split(maxSplits: 2, whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count >= 2 else { return nil }
        return "\(parts[0]) \(parts[1])"
    }
}
