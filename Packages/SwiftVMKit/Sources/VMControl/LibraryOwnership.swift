import Darwin.membership
import Foundation

/// Held before opening either index: startup cleanup would otherwise discard another app's work.
public final class LibraryOwnership: Sendable {
    enum Problem: Error, LocalizedError {
        case inUse, unsafeDirectory, unsafeFile, unsafeSocket

        var errorDescription: String? {
            switch self {
            case .inUse: "Another copy of SwiftVM is using this data folder. Use that copy or quit it first. To keep separate libraries, set SWIFTVM_HOME to another folder."
            case .unsafeDirectory: "In the Finder, choose Get Info for the data folder. Make sure you own it and only you have write access."
            case .unsafeFile: "SwiftVM can't safely lock library.lock. Check that it is a regular file owned by you, with no other links or write access for others."
            case .unsafeSocket: "SwiftVM can't replace control.sock. Check that it is a socket owned by you."
            }
        }
    }

    public let directory: URL
    let socketURL: URL
    private let descriptor: Int32

    public init(socketURL: URL = ControlPaths.socket) throws {
        self.socketURL = socketURL
        directory = socketURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var folder = stat()
        guard stat(directory.path, &folder) == 0 else { throw ControlSocketError.system("inspect data folder", errno) }
        guard folder.st_mode & S_IFMT == S_IFDIR, folder.st_uid == getuid(), folder.st_mode & 0o022 == 0 else {
            throw Problem.unsafeDirectory
        }
        try Self.checkAccess(acl_get_file(directory.path, ACL_TYPE_EXTENDED), refusing: .unsafeDirectory)

        let file = directory.appending(path: "library.lock")
        let descriptor = open(file.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard descriptor >= 0 else { throw ControlSocketError.system("open library.lock", errno) }
        do {
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { throw ControlSocketError.system("inspect library.lock", errno) }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1,
                  info.st_mode & 0o022 == 0 else { throw Problem.unsafeFile }
            try Self.checkAccess(acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED), refusing: .unsafeFile)
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                if errno == EWOULDBLOCK { throw Problem.inUse }
                throw ControlSocketError.system("lock library.lock", errno)
            }
            var named = stat()
            guard lstat(file.path, &named) == 0, named.st_dev == info.st_dev, named.st_ino == info.st_ino else {
                throw Problem.unsafeFile
            }
            // An older copy may own the socket without holding the lock.
            try ControlSocket.removeStaleSocket(at: socketURL)
        } catch {
            close(descriptor)
            throw error
        }
        self.descriptor = descriptor
    }

    /// An access list can let another user replace the lock even in a folder with mode 0700.
    private static func checkAccess(_ acl: acl_t?, refusing problem: Problem) throws {
        guard let acl else {
            // Darwin reports ENOENT when the file has no access list.
            if errno == ENOENT { return }
            throw ControlSocketError.system("read access list", errno)
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        let changes = ACL_WRITE_DATA.rawValue | ACL_APPEND_DATA.rawValue | ACL_DELETE.rawValue | ACL_DELETE_CHILD.rawValue
            | ACL_WRITE_ATTRIBUTES.rawValue | ACL_WRITE_EXTATTRIBUTES.rawValue | ACL_WRITE_SECURITY.rawValue | ACL_CHANGE_OWNER.rawValue
        var entry: acl_entry_t?
        var index: Int32 = 0
        while acl_get_entry(acl, index, &entry) == 0 {
            index += 1
            var tag = ACL_UNDEFINED_TAG
            var mask: acl_permset_mask_t = 0
            guard acl_get_tag_type(entry, &tag) == 0, acl_get_permset_mask_np(entry, &mask) == 0 else { throw problem }
            guard tag == ACL_EXTENDED_ALLOW, mask & UInt64(changes) != 0 else { continue }
            guard let id = acl_get_qualifier(entry) else { throw problem }
            defer { acl_free(id) }
            var user: id_t = 0
            var kind: Int32 = 0
            guard mbr_uuid_to_id(id.assumingMemoryBound(to: UInt8.self), &user, &kind) == 0,
                  kind == ID_TYPE_UID, user == getuid() else { throw problem }
        }
    }

    deinit {
        // Never unlink the file. The next app must lock the same inode, even after a crash.
        close(descriptor)
    }
}
