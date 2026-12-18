import Foundation

public enum ControlSocketError: Error, LocalizedError, Equatable {
    case pathTooLong(String)
    case system(String, Int32)
    case inUse
    case unsafeSocket
    case appNotRunning
    case connectionClosed
    case invalidMessage

    public var errorDescription: String? {
        switch self {
        case .pathTooLong(let path): "The control socket path is too long: \(path)"
        case .system(let operation, let code): "\(operation) failed: \(String(cString: strerror(code)))"
        case .inUse: "Another copy of SwiftVM is using this data folder. Use that copy or quit it first. To keep separate libraries, set SWIFTVM_HOME to another folder."
        case .unsafeSocket: "SwiftVM can't replace control.sock. Check that it is a socket owned by you."
        case .appNotRunning: "\(AppIdentity.current.name) isn't running. Open the app first."
        case .connectionClosed: "The app closed the connection before answering."
        case .invalidMessage: "Received a message that couldn't be understood."
        }
    }
}

/// Low-level Unix domain socket helpers shared by the app's server and the command-line client.
public enum ControlSocket {
    static func address(for url: URL) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let path = url.path
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < capacity else { throw ControlSocketError.pathTooLong(path) }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: path.utf8)
        }
        return address
    }

    public static func removeStaleSocket(at url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return }
            throw ControlSocketError.system("inspect control socket", errno)
        }
        guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid(), info.st_nlink == 1 else {
            throw ControlSocketError.unsafeSocket
        }
        // A live listener with a full queue can refuse a connection just like a stale socket. Ask
        // the kernel to remove the socket only if it is no longer in use.
        guard unlinkat(AT_FDCWD, url.path, AT_NODELETEBUSY) == 0 else {
            if errno == ENOENT { return }
            if errno == EBUSY { throw ControlSocketError.inUse }
            throw ControlSocketError.system("remove stale control socket", errno)
        }
    }

    /// Creates a listening socket at `url`, replacing a stale one. Only the current user can connect.
    public static func listen(at url: URL) throws -> Int32 {
        var address = try address(for: url)
        try removeStaleSocket(at: url)
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw ControlSocketError.system("socket", errno) }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            let code = errno
            close(descriptor)
            throw ControlSocketError.system("bind", code)
        }
        guard chmod(url.path, 0o600) == 0 else {
            let code = errno
            close(descriptor)
            throw ControlSocketError.system("set control socket permissions", code)
        }
        guard Darwin.listen(descriptor, 8) == 0 else {
            let code = errno
            close(descriptor)
            throw ControlSocketError.system("listen", code)
        }
        return descriptor
    }

    public static func connect(to url: URL) throws -> Int32 {
        var address = try address(for: url)
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw ControlSocketError.system("socket", errno) }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            let code = errno
            close(descriptor)
            if code == ENOENT || code == ECONNREFUSED {
                throw ControlSocketError.appNotRunning
            }
            throw ControlSocketError.system("connect", code)
        }
        return descriptor
    }

    /// Reads up to and including the next newline; returns the line without it, or `nil` at end of stream.
    public static func readLine(from descriptor: Int32) -> Data? {
        var line = Data()
        var byte: UInt8 = 0
        while true {
            let count = read(descriptor, &byte, 1)
            if count == 1 {
                if byte == UInt8(ascii: "\n") { return line }
                line.append(byte)
            } else if count == 0 {
                return line.isEmpty ? nil : line
            } else if errno != EINTR {
                return nil
            }
        }
    }

    public static func writeLine(_ data: Data, to descriptor: Int32) throws {
        var message = data
        message.append(UInt8(ascii: "\n"))
        try message.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if written > 0 {
                    offset += written
                } else if errno != EINTR {
                    throw ControlSocketError.system("write", errno)
                }
            }
        }
    }
}

/// Sends requests to the running app.
public struct ControlClient: Sendable {
    public let socketURL: URL
    private let connector: @Sendable (URL) throws -> Int32

    public init(socketURL: URL = ControlPaths.socket, connect: @escaping @Sendable (URL) throws -> Int32 = ControlSocket.connect) {
        self.socketURL = socketURL
        connector = connect
    }

    public func connect() throws -> Int32 {
        try connector(socketURL)
    }

    /// Sends `request` and waits for the app's answer, however long the operation takes.
    public func send(_ request: ControlRequest) throws -> ControlResponse {
        let descriptor = try connect()
        defer { close(descriptor) }
        return try exchange(request, over: descriptor)
    }

    /// Sends a request that turns the connection into a byte stream, such as ``ControlRequest/Command/console``.
    ///
    /// If the app agrees, the returned descriptor carries the stream and is the caller's to close. If it
    /// refuses, the descriptor is `nil` and the response says why.
    public func openStream(_ request: ControlRequest) throws -> (response: ControlResponse, descriptor: Int32?) {
        let descriptor = try connect()
        do {
            let response = try exchange(request, over: descriptor)
            guard response.ok else {
                close(descriptor)
                return (response, nil)
            }
            return (response, descriptor)
        } catch {
            close(descriptor)
            throw error
        }
    }

    /// A caller with a deadline owns the socket so it can interrupt the request as well as the stream.
    public func exchange(_ request: ControlRequest, over descriptor: Int32) throws -> ControlResponse {
        try ControlSocket.writeLine(JSONEncoder().encode(request), to: descriptor)
        guard let line = ControlSocket.readLine(from: descriptor) else {
            throw ControlSocketError.connectionClosed
        }
        guard let response = try? JSONDecoder().decode(ControlResponse.self, from: line) else {
            throw ControlSocketError.invalidMessage
        }
        return response
    }
}
