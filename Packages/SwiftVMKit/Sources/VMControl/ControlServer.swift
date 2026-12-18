import Foundation
import SwiftVMProtocol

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

    public init(
        ownership: LibraryOwnership, handler: @escaping Handler, streamHandler: StreamHandler? = nil,
        afterQuit: (@Sendable () -> Void)? = nil, connectionChanged: (@Sendable (_ opened: Bool) -> Void)? = nil
    ) throws {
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
            connectionChanged?(true)
            Task.detached {
                // A request can still be changing the library after the server stops accepting.
                defer { withExtendedLifetime(ownership) {} }
                await Self.serve(connection, handler: handler, streamHandler: streamHandler, afterQuit: afterQuit)
                connectionChanged?(false)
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

    static func serve(
        _ connection: Int32, handler: @escaping Handler, streamHandler: StreamHandler?, afterQuit: (@Sendable () -> Void)?
    ) async {
        defer { close(connection) }
        var clientFeatures: [String]?
        while let line = ControlSocket.readLine(from: connection) {
            let request = try? JSONDecoder().decode(ControlRequest.self, from: line)
            var response = ControlResponse.failure("The request couldn't be understood.")
            var stream: Stream?
            if var request, request.command.opensStream {
                if request.command == .subscribe { request.features = clientFeatures }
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
                if request.command == .hello { clientFeatures = response.ok ? request.features : nil }
            }
            // Let the tool receive its answer before the host exits. A tool that hung up can't undo an agreed quit.
            defer {
                if request?.command == .quit, response.ok { afterQuit?() }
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
