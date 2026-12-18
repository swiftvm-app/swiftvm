import Darwin
import Darwin.membership
import Foundation
import SwiftVMProtocol
import Synchronization

/// Exclusive use of a package by a controller and its backends. The ownership file is never removed.
public final class PackageOwnership: Sendable {
    public enum Problem: Error, LocalizedError, Equatable {
        case inUse, unsafePackage, unsafeFile, changedConfiguration, changedSavedState, resourcesInUse

        public var errorDescription: String? {
            switch self {
            case .inUse: "The virtual machine package is already in use by another controller or backend."
            case .unsafePackage: "The virtual machine package must be owned by this user and not writable by other users."
            case .unsafeFile: "The virtual machine's ownership or resource file is unsafe; exclusive use could not be established."
            case .changedConfiguration: "The virtual machine's settings changed in another copy of SwiftVM. Quit and reopen this copy before trying again."
            case .changedSavedState: "The virtual machine's saved memory changed in another copy of SwiftVM. Quit and reopen this copy before trying again."
            case .resourcesInUse: "A backend still holds the virtual machine's files. Wait for it to finish stopping before trying again."
            }
        }
    }

    /// A snapshot or restart must keep the same lock while waiting for the backend's share to go away.
    private final class Lock: Sendable {
        let directory: Int32
        let descriptor: Int32
        let device: dev_t
        let inode: ino_t
        let runtimeResources = Mutex<Set<String>>([])
        let hasBackend = Mutex(false)

        init(directory: Int32, descriptor: Int32, folder: stat) {
            self.directory = directory
            self.descriptor = descriptor
            device = folder.st_dev
            inode = folder.st_ino
        }

        deinit {
            // A surviving child shares this open-file description. Closing our copy must not unlock its.
            close(descriptor)
            close(directory)
        }
    }

    private let lock: Lock
    private let isBackend: Bool

    func forBackend() throws -> PackageOwnership {
        try lock.hasBackend.withLock { active in
            guard !active else { throw Problem.resourcesInUse }
            active = true
        }
        return PackageOwnership(backendOf: lock)
    }

    private init(backendOf lock: Lock) {
        self.lock = lock
        isBackend = true
    }

    deinit {
        if isBackend { lock.hasBackend.withLock { $0 = false } }
    }

    /// Checks the saved configuration and native resources only after acquiring the package lock.
    public convenience init(in bundle: VMBundle, configuration: VMConfiguration) throws {
        try self.init(at: bundle.url)
        try requireConfiguration(configuration, in: bundle)
        try requireReleasedResources(for: configuration)
        try requireMatches(bundle)
    }

    func requireConfiguration(_ configuration: VMConfiguration, in bundle: VMBundle) throws {
        var data = Data()
        try withReleasedResource(bundle.configurationURL.lastPathComponent) { descriptor, _ in
            data = try FileHandle(fileDescriptor: descriptor, closeOnDealloc: false).readToEnd() ?? Data()
        }
        var saved = try VMBundle.decoder.decode(VMConfiguration.self, from: data)
        if saved == configuration { return }
        // Old packages generate a date and port forwarding IDs each time they are read. Only a
        // value that was actually saved can have changed since this controller opened the machine.
        let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        if fields?["createdAt"] == nil || fields?["createdAt"] is NSNull {
            saved.createdAt = configuration.createdAt
        }
        let interfaces = fields?["networkInterfaces"] as? [[String: Any]] ?? []
        for (index, interface) in interfaces.enumerated() {
            guard saved.networkInterfaces.indices.contains(index), configuration.networkInterfaces.indices.contains(index),
                  let rules = interface["portForwards"] as? [[String: Any]] else { throw Problem.changedConfiguration }
            let known = configuration.networkInterfaces[index].portForwards
            for (rule, fields) in rules.enumerated() where fields["id"] == nil || fields["id"] is NSNull {
                guard known.indices.contains(rule), saved.networkInterfaces[index].portForwards.indices.contains(rule) else {
                    throw Problem.changedConfiguration
                }
                saved.networkInterfaces[index].portForwards[rule].id = known[rule].id
            }
        }
        // ISO-8601 storage drops subsecond creation dates.
        guard try VMBundle.encoder.encode(saved) == VMBundle.encoder.encode(configuration) else {
            throw Problem.changedConfiguration
        }
    }

    /// Another library can resume and suspend again without changing a single setting.
    struct SavedState: Equatable {
        private let device: dev_t
        private let inode: ino_t
        private let seconds: Int
        private let nanoseconds: Int

        init?(in bundle: VMBundle) {
            var file = stat()
            guard lstat(bundle.savedStateURL.path, &file) == 0 else { return nil }
            self.init(file)
        }

        init(_ file: stat) {
            device = file.st_dev
            inode = file.st_ino
            seconds = file.st_mtimespec.tv_sec
            nanoseconds = file.st_mtimespec.tv_nsec
        }
    }

    func requireSavedState(_ expected: SavedState?, in bundle: VMBundle) throws {
        var actual: SavedState?
        try withReleasedResource(bundle.savedStateURL.lastPathComponent, required: false) { _, file in
            actual = SavedState(file)
        }
        guard expected == actual else { throw Problem.changedSavedState }
    }

    /// Native objects can release their files after the backend object itself has gone away.
    public func requireReleasedResources(for configuration: VMConfiguration) throws {
        guard !lock.hasBackend.withLock({ $0 }) else { throw Problem.resourcesInUse }
        try requireUnchangedLock()
        for disk in configuration.disks {
            try withReleasedResource(disk.fileName)
        }
        if configuration.os.family == .macOS {
            try withReleasedResource("aux.img")
        } else {
            // Both engines create this on first boot, while holding package ownership.
            try requireRuntimeResource("efi-vars.fd", required: false)
        }
        try requireRuntimeResource("tpm-state.bin", required: false)
    }

    /// Native teardown has no file-release event. Only while it is still busy, retry the nonblocking
    /// opens every 100 ms off the main actor, keeping other controllers excluded throughout.
    @concurrent public func waitForReleasedResources(for configuration: VMConfiguration) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while true {
            do {
                try requireReleasedResources(for: configuration)
                return
            } catch Problem.resourcesInUse where ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// A provider that creates first-boot firmware or a TPM must require that evidence thereafter,
    /// including on teardown: a vanished runtime file is not an uninitialized package.
    public func expectRuntimeResource(_ name: String) throws {
        try Self.checkFileName(name)
        _ = lock.runtimeResources.withLock { $0.insert(name) }
    }

    /// A restore must find the firmware and keys the guest was using, even on a fresh claim.
    package func requireRuntimeResource(_ name: String, required: Bool = true) throws {
        let known = lock.runtimeResources.withLock { $0.contains(name) }
        try withReleasedResource(name, required: required || known) { _, _ in
            _ = lock.runtimeResources.withLock { $0.insert(name) }
        }
    }

    /// Only for a newly and exclusively created directory, before its configuration or disks exist.
    static func claimNewBundle(_ bundle: VMBundle) throws -> PackageOwnership {
        try PackageOwnership(at: bundle.url)
    }

    private init(at url: URL) throws {
        guard !url.path.utf8.contains(0) else { throw Problem.unsafePackage }
        let directory = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw Self.systemError() }
        var descriptor: Int32 = -1
        do {
            var folder = stat()
            guard fstat(directory, &folder) == 0 else { throw Self.systemError() }
            guard folder.st_uid == getuid(), folder.st_mode & 0o022 == 0 else { throw Problem.unsafePackage }
            try Self.checkAccess(directory, refusing: .unsafePackage)
            // Only a child explicitly handed the lock by its backend should keep this machine busy.
            descriptor = openat(directory, "package.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_CLOFORK | O_NONBLOCK, 0o600)
            guard descriptor >= 0 else { throw Self.systemError() }
            var file = stat()
            guard fstat(descriptor, &file) == 0 else { throw Self.systemError() }
            guard Self.isSafe(file) else { throw Problem.unsafeFile }
            try Self.checkAccess(descriptor, refusing: .unsafeFile)
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                if errno == EWOULDBLOCK { throw Problem.inUse }
                throw Self.systemError()
            }
            var named = stat()
            guard fstatat(directory, "package.lock", &named, AT_SYMLINK_NOFOLLOW) == 0,
                  named.st_dev == file.st_dev, named.st_ino == file.st_ino else { throw Problem.unsafeFile }
            lock = Lock(directory: directory, descriptor: descriptor, folder: folder)
            isBackend = false
        } catch {
            if descriptor >= 0 { close(descriptor) }
            close(directory)
            throw error
        }
    }

    /// The caller closes this duplicate after handing it to the child. A spawn launcher must make a
    /// temporary handoff copy with close-on-fork cleared before its file actions run.
    public func duplicateDescriptor() throws -> Int32 {
        try requireUnchangedLock()
        let copy = fcntl(lock.descriptor, F_DUPFD_CLOEXEC, 64)
        guard copy >= 0 else { throw Self.systemError() }
        guard fcntl(copy, F_SETFD, FD_CLOEXEC | FD_CLOFORK) == 0 else {
            let error = Self.systemError()
            close(copy)
            throw error
        }
        return copy
    }

    /// Allows a retained runtime owner to perform live changes without reacquiring its own lock.
    public func requireMatches(_ bundle: VMBundle) throws {
        var folder = stat()
        guard stat(bundle.url.path, &folder) == 0, folder.st_dev == lock.device, folder.st_ino == lock.inode,
              folder.st_uid == getuid(), folder.st_mode & 0o022 == 0 else { throw Problem.unsafePackage }
        try requireUnchangedLock()
    }

    private func requireUnchangedLock() throws {
        var file = stat(), named = stat()
        guard fstat(lock.descriptor, &file) == 0, fstatat(lock.directory, "package.lock", &named, AT_SYMLINK_NOFOLLOW) == 0,
              Self.isSafe(file), file.st_dev == named.st_dev, file.st_ino == named.st_ino else { throw Problem.unsafeFile }
        try Self.checkAccess(lock.directory, refusing: .unsafePackage)
        try Self.checkAccess(lock.descriptor, refusing: .unsafeFile)
    }

    /// Mode bits alone don't reveal a grant to replace the lock or change a protected file.
    private static func checkAccess(_ descriptor: Int32, refusing problem: Problem) throws {
        guard let acl = acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED) else {
            // Darwin reports ENOENT for a file with no access list.
            if errno == ENOENT { return }
            throw systemError()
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

    private static func isSafe(_ file: stat) -> Bool {
        file.st_mode & S_IFMT == S_IFREG && file.st_uid == getuid() && file.st_nlink == 1 && file.st_mode & 0o022 == 0
    }

    private static func checkFileName(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.unicodeScalars.contains("/"), !name.utf8.contains(0),
              name.caseInsensitiveCompare("package.lock") != .orderedSame else { throw Problem.unsafeFile }
    }

    private func withReleasedResource(_ name: String, required: Bool = true, inspect: (Int32, stat) throws -> Void = { _, _ in }) throws {
        try Self.checkFileName(name)
        var named = stat()
        guard fstatat(lock.directory, name, &named, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT, !required { return }
            throw Self.systemError()
        }
        guard Self.isSafe(named) else { throw Problem.unsafeFile }
        // Darwin's atomic open conflicts with flock, POSIX and open-file-description locks. Opening
        // first and then testing the lock would release our own POSIX locks when we closed the probe.
        let file = openat(lock.directory, name, O_RDONLY | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else {
            if errno == EWOULDBLOCK { throw Problem.resourcesInUse }
            throw Self.systemError()
        }
        defer { close(file) }
        var opened = stat()
        guard fstat(file, &opened) == 0 else { throw Self.systemError() }
        guard Self.isSafe(opened), opened.st_dev == named.st_dev, opened.st_ino == named.st_ino else { throw Problem.unsafeFile }
        try Self.checkAccess(file, refusing: .unsafeFile)
        try inspect(file, opened)
    }

    private static func systemError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
