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

    func hello(_ request: ControlRequest) -> ControlResponse {
        guard let version = request.protocolVersion, version > 0,
              request.name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            return .failure("Hello needs a positive protocol version and a client name.")
        }
        // The app and daemon serve the same requests, but only the app can open a window.
        var features = ControlRequest.Command.allCases.filter {
            $0 != .hello && ($0 != .open || showMachine != nil)
        }.map(\.rawValue)
        features.append("snapshot-actions")
        if displayListener != nil { features.append("display") }
        var response = ControlResponse(ok: true)
        response.hello = ProtocolHello(
            programVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development",
            features: features
        )
        return response
    }
}
