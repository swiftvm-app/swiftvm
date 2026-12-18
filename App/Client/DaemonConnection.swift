import Foundation
import SwiftVMProtocol

nonisolated struct DaemonConnection: Sendable {
    private struct Problem: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    func send(_ request: ControlRequest) async throws -> ControlResponse {
        try await withClient(for: request.command) { client in
            var request = request
            request.interactive = true
            let response = try client.send(request)
            guard response.ok else { throw Problem(response.error ?? "The command failed.") }
            return response
        }
    }

    func subscribe() async throws -> AsyncThrowingStream<StateEvent, Error> {
        try await withClient(for: .subscribe) { client in
            let (response, descriptor) = try client.openStream(ControlRequest(command: .subscribe))
            guard let descriptor else { throw Problem(response.error ?? "Couldn't subscribe to state changes.") }
            return events(from: descriptor)
        }
    }

    func displayService() async throws -> (String, ProtocolHello) {
        try await withClient(for: .hello) { client in
            let response = try client.send(.hello(name: AppIdentity.current.name))
            guard response.ok, let hello = response.hello else {
                throw Problem(response.error ?? "The daemon didn't report its protocol version.")
            }
            return (DaemonService().display, hello)
        }
    }

    /// ControlClient and the bundled tool both wait for an answer. Keep those waits off the
    /// main actor and the cooperative pool, including when the host is starting.
    private func withClient<Value: Sendable>(
        for command: ControlRequest.Command, _ work: @escaping @Sendable (ControlClient) throws -> Value
    ) async throws -> Value {
        try await withCheckedThrowingContinuation { result in
            DispatchQueue.global().async {
                let client = ControlClient { socket in try connect(to: socket, for: command) }
                result.resume(with: Result { try work(client) })
            }
        }
    }

    /// Negotiate on the very connection that takes the command. Only retry before sending it.
    private func connect(to socket: URL, for command: ControlRequest.Command) throws -> Int32 {
        let descriptor: Int32
        do {
            descriptor = try ControlSocket.connect(to: socket)
        } catch ControlSocketError.appNotRunning {
            try startDaemon()
            descriptor = try ControlSocket.connect(to: socket)
        }
        do {
            var quiet: Int32 = 1
            guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &quiet, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                throw ControlSocketError.system("configure control socket", errno)
            }
            if command == .hello { return descriptor }
            let response = try ControlClient(socketURL: socket).exchange(.hello(name: AppIdentity.current.name), over: descriptor)
            guard response.ok, let hello = response.hello else {
                throw Problem(response.error ?? "The daemon didn't report its protocol version.")
            }
            guard hello.offers(command.rawValue) else {
                throw Problem("SwiftVM \(hello.programVersion) doesn't support \(command.rawValue) with protocol version \(ProtocolHello.currentVersion).")
            }
            guard command == .subscribe || hello.offers("interactive") else {
                throw Problem("SwiftVM \(hello.programVersion) doesn't support interactive requests.")
            }
            return descriptor
        } catch {
            close(descriptor)
            throw error
        }
    }

    private func startDaemon() throws {
        let tool = Process()
        tool.executableURL = Bundle.main.bundleURL.appending(path: "Contents/Helpers/swiftvm")
        tool.arguments = ["daemon", "start"]
        let errors = Pipe()
        tool.standardError = errors
        try tool.run()
        let data = errors.fileHandleForReading.readDataToEndOfFile()
        tool.waitUntilExit()
        guard tool.terminationStatus == 0 else {
            let reason = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Problem(reason.isEmpty ? "Couldn't start the SwiftVM daemon." : reason)
        }
    }

    private func events(from descriptor: Int32) -> AsyncThrowingStream<StateEvent, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingOldest(256)) { events in
            let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .global())
            // Only the source's handler touches these buffers. Read in chunks so a partial line
            // never ties up a thread or prevents cancellation.
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            var pending = Data()
            source.setEventHandler {
                do {
                    let count = recv(descriptor, &buffer, buffer.count, MSG_DONTWAIT)
                    if count < 0, errno == EINTR || errno == EAGAIN { return }
                    guard count >= 0 else { throw ControlSocketError.system("read state changes", errno) }
                    guard count > 0 else { throw Problem("The daemon closed the state stream.") }
                    var bytes = buffer.prefix(count)
                    while let end = bytes.firstIndex(of: UInt8(ascii: "\n")) {
                        pending.append(contentsOf: bytes[..<end])
                        bytes = bytes[(end + 1)...]
                        let event = try StateEvent.read(pending)
                        pending.removeAll()
                        guard let event else { continue }
                        // Missing even one removal would leave stale state until the next snapshot.
                        if case .dropped = events.yield(event) { throw Problem("Too many pending state changes.") }
                    }
                    pending.append(contentsOf: bytes)
                } catch {
                    events.finish(throwing: error)
                }
            }
            source.setCancelHandler { close(descriptor) }
            events.onTermination = { _ in source.cancel() }
            source.resume()
        }
    }
}
