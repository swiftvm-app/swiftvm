import Foundation
import SwiftVMProtocol
import VMControl

extension MachineHost {
    /// Lets the command-line tool drive the machines in this library.
    public func startControlServer(connectionChanged: (@Sendable (_ opened: Bool) -> Void)? = nil) throws {
        controlServer = try ControlServer(
            ownership: libraryOwnership,
            handler: { [weak self] request in
                await self?.handle(request) ?? .failure("\(AppIdentity.current.name) is shutting down.")
            },
            streamHandler: { [weak self] request in
                await self?.openStream(request) ?? (.failure("\(AppIdentity.current.name) is shutting down."), nil)
            },
            afterQuit: { [weak self] in
                Task { await self?.finishQuitWithoutApp() }
            },
            connectionChanged: connectionChanged
        )
    }

    public func stopControlServer() {
        controlServer?.invalidate()
        controlServer = nil
    }
}
