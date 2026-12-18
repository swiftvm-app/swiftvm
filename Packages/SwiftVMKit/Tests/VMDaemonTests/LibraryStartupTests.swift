import Foundation
import SwiftVMProtocol
import Testing
import VMControl
import VMCore
import VMDaemon

@Suite struct LibraryStartupTests {
    @MainActor
    @Test(.timeLimit(.minutes(1))) func aSecondHostLeavesTheCreationAndTheFirstHostsSocketAlone() async throws {
        let home = URL(fileURLWithPath: "/tmp/swiftvm-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let socket = home.appending(path: "control.sock")
        let server = try ControlServer(socketURL: socket, handler: { _ in ControlResponse(ok: true, note: "first") })
        defer { withExtendedLifetime(server) {} }
        let library = VMLibrary(rootDirectory: home)
        let staged = try library.makeStagingBundleURL()
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: false)

        // The second host must stop before startup cleanup mistakes the first app's work for leftovers.
        await #expect(processExitsWith: .exitCode(1)) { [path = home.path as String] in
            alarm(10)
            guard setenv(ControlPaths.homeEnvironmentKey, path, 1) == 0 else { _exit(2) }
            do {
                _ = try await MachineHost(qemuInstallation: nil, guestAgentProgram: nil, defaultsDomain: nil)
            } catch ControlSocketError.inUse {
                _exit(1)
            } catch {
                _exit(3)
            }
            _exit(0)
        }
        #expect(FileManager.default.fileExists(atPath: staged.path))

        let (answers, reply) = AsyncThrowingStream.makeStream(of: ControlResponse.self)
        Thread.detachNewThread {
            do {
                reply.yield(try ControlClient(socketURL: socket).send(ControlRequest(command: .list)))
                reply.finish()
            } catch { reply.finish(throwing: error) }
        }
        var iterator = answers.makeAsyncIterator()
        #expect(try await iterator.next()?.note == "first")
    }
}
