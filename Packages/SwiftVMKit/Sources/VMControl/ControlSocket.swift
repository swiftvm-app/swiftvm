import Foundation

public enum ControlSocketError: Error, LocalizedError {
    case pathTooLong(String)
    case system(String, Int32)
    case appNotRunning
    case connectionClosed
    case invalidMessage

    public var errorDescription: String? {
        switch self {
        case .pathTooLong(let path): "The control socket path is too long: \(path)"
        case .system(let operation, let code): "\(operation) failed: \(String(cString: strerror(code)))"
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

    static func removeStaleSocket(at url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return }
            throw ControlSocketError.system("inspect control socket", errno)
        }
        guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid(), info.st_nlink == 1 else {
            throw LibraryOwnership.Problem.unsafeSocket
        }
        // A live listener with a full queue can refuse a connection just like a stale socket. Ask
        // the kernel to remove the socket only if it is no longer in use.
        guard unlinkat(AT_FDCWD, url.path, AT_NODELETEBUSY) == 0 else {
            if errno == ENOENT { return }
            if errno == EBUSY { throw LibraryOwnership.Problem.inUse }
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

    public init(socketURL: URL = ControlPaths.socket) {
        self.socketURL = socketURL
    }

    /// Sends `request` and waits for the app's answer, however long the operation takes.
    public func send(_ request: ControlRequest) throws -> ControlResponse {
        let descriptor = try ControlSocket.connect(to: socketURL)
        defer { close(descriptor) }
        return try exchange(request, over: descriptor)
    }

    /// Sends a request that turns the connection into a byte stream, such as ``ControlRequest/Command/console``.
    ///
    /// If the app agrees, the returned descriptor carries the stream and is the caller's to close. If it
    /// refuses, the descriptor is `nil` and the response says why.
    public func openStream(_ request: ControlRequest) throws -> (response: ControlResponse, descriptor: Int32?) {
        let descriptor = try ControlSocket.connect(to: socketURL)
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
    package func exchange(_ request: ControlRequest, over descriptor: Int32) throws -> ControlResponse {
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

/// Tells when a tool has gone from a connection on which it says nothing after its request.
public enum ControlHangUp {
    /// Calls `gone` once when the other side of `connection` hangs up. Cancel what this returns before
    /// the connection is closed.
    public static func watch(_ connection: Int32, gone: @escaping @Sendable () -> Void) -> any DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: connection, queue: .global())
        source.setEventHandler { [weak source] in
            var byte: UInt8 = 0
            guard recv(connection, &byte, 1, MSG_PEEK) == 0 else { return }
            source?.cancel()
            gone()
        }
        source.resume()
        return source
    }
}

/// Accepts control connections off the main thread and hands each request to `handler`.
public final class ControlServer: Sendable {
    public typealias Handler = @Sendable (ControlRequest) async -> ControlResponse
    /// Takes over a connection as a byte stream. The connection is closed when it returns.
    public typealias Stream = @Sendable (Int32) async -> Void
    /// Answers a request that opens a stream (``ControlRequest/Command/opensStream``). With a successful
    /// answer comes what serves the stream; whatever the stream needs is set up before answering, so that
    /// a failure to do so can still be the answer.
    public typealias StreamHandler = @Sendable (ControlRequest) async -> (response: ControlResponse, stream: Stream?)

    private let listener: any DispatchSourceRead
    private let ownership: LibraryOwnership
    /// A replacement at the same path isn't this server's to remove.
    private let socketFile: (device: dev_t, inode: ino_t)?

    public convenience init(socketURL: URL = ControlPaths.socket, handler: @escaping Handler, streamHandler: StreamHandler? = nil) throws {
        try self.init(ownership: LibraryOwnership(socketURL: socketURL), handler: handler, streamHandler: streamHandler)
    }

    public init(ownership: LibraryOwnership, handler: @escaping Handler, streamHandler: StreamHandler? = nil) throws {
        self.ownership = ownership
        let descriptor = try ControlSocket.listen(at: ownership.socketURL)
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else {
            let code = errno
            close(descriptor)
            throw ControlSocketError.system("configure control socket", code)
        }
        var information = stat()
        socketFile = lstat(ownership.socketURL.path, &information) == 0 ? (information.st_dev, information.st_ino) : nil
        signal(SIGPIPE, SIG_IGN)
        listener = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .global())
        listener.setEventHandler { [weak listener] in
            let connection = accept(descriptor, nil, nil)
            guard connection >= 0 else {
                // A permanent error would leave the listener readable without making progress.
                if errno != EINTR && errno != EAGAIN && errno != ECONNABORTED { listener?.cancel() }
                return
            }
            // Accepted sockets inherit the listener's flags, but requests and streams use blocking I/O.
            guard fcntl(connection, F_SETFL, 0) == 0 else { close(connection); return }
            Task.detached {
                // A request can still be changing the library after the server stops accepting.
                defer { withExtendedLifetime(ownership) {} }
                await Self.serve(connection, handler: handler, streamHandler: streamHandler)
            }
        }
        // Closing before the last accept returns can let it take a connection from another library
        // that was given the same descriptor number.
        listener.setCancelHandler {
            close(descriptor)
            withExtendedLifetime(ownership) {}
        }
        listener.resume()
    }

    deinit {
        invalidate()
        listener.cancel()
    }

    /// Removes the socket so clients see that the app is gone, without giving up the library.
    public func invalidate() {
        let socketURL = ownership.socketURL
        var information = stat()
        guard let socketFile, lstat(socketURL.path, &information) == 0,
              information.st_dev == socketFile.device, information.st_ino == socketFile.inode
        else { return }
        unlink(socketURL.path)
    }

    /// Unlike a desktop stream, a control connection may already have the next request queued.
    /// EV_CLEAR reports each change once, so unread bytes neither hide EOF nor keep waking the app.
    static func observeShutdown(_ request: ControlRequest, on connection: Int32, handler: @escaping Handler) async throws -> ControlResponse {
        let queue = kqueue()
        guard queue >= 0 else { throw ControlSocketError.system("kqueue", errno) }
        var change = kevent(ident: UInt(connection), filter: Int16(EVFILT_READ), flags: UInt16(EV_ADD | EV_CLEAR),
                            fflags: 0, data: 0, udata: nil)
        guard fcntl(queue, F_SETFD, FD_CLOEXEC) == 0, kevent(queue, &change, 1, nil, 0, nil) == 0 else {
            let error = ControlSocketError.system("watch hangup", errno)
            close(queue)
            throw error
        }
        // Only submit the request once registration succeeds. A setup error must mean nothing was sent.
        let source = DispatchSource.makeReadSource(fileDescriptor: queue, queue: .global())
        let work = Task { await handler(request) }
        source.setEventHandler {
            var event = kevent()
            var immediate = timespec(tv_sec: 0, tv_nsec: 0)
            let count = kevent(queue, nil, 0, &event, 1, &immediate)
            if count < 0, errno == EINTR { return }
            if count < 0 || (count > 0 && Int32(event.flags) & (EV_EOF | EV_ERROR) != 0) { work.cancel() }
        }
        source.setCancelHandler { close(queue) }
        source.resume()
        defer { source.cancel() }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    private static func serve(_ connection: Int32, handler: @escaping Handler, streamHandler: StreamHandler?) async {
        defer { close(connection) }
        while let line = ControlSocket.readLine(from: connection) {
            let request = try? JSONDecoder().decode(ControlRequest.self, from: line)
            var response = ControlResponse.failure("The request couldn't be understood.")
            var stream: Stream?
            if let request, request.command.opensStream {
                if let streamHandler {
                    (response, stream) = await streamHandler(request)
                } else {
                    response = .failure("This command isn't available.")
                }
            } else if let request, request.command == .shutdownOnce {
                do {
                    response = try await observeShutdown(request, on: connection, handler: handler)
                } catch {
                    response = .failure(error.localizedDescription)
                }
            } else if let request {
                response = await handler(request)
            }
            guard let data = try? JSONEncoder().encode(response) else { return }
            do {
                try ControlSocket.writeLine(data, to: connection)
            } catch {
                return
            }
            if response.ok, let stream {
                await stream(connection)
                return
            }
        }
    }
}
