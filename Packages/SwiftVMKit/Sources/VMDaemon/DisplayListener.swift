import Foundation
import Security
import SwiftVMProtocol
import XPC

func displayMessage(_ name: String) -> xpc_object_t {
    let message = xpc_dictionary_create_empty()
    xpc_dictionary_set_string(message, DisplayMessage.what, name)
    return message
}

@MainActor
final class DisplayListener {
    private let listener: xpc_connection_t

    init?(service: String, host: MachineHost) {
        guard let requirement = Self.peerRequirement() else { return nil }
        listener = xpc_connection_create_mach_service(service, .main, UInt64(XPC_CONNECTION_MACH_SERVICE_LISTENER))
        Self.listen(listener) { peer in
            // A foreground daemon has no launchd job to register its Mach service.
            if xpc_get_type(peer) == XPC_TYPE_ERROR {
                host.displayListener = nil
                return
            }
            guard xpc_get_type(peer) == XPC_TYPE_CONNECTION else { return }
            // XPC gets the effective UID from the peer's audit token, independently of its messages.
            guard Self.accepts(peerUID: { xpc_connection_get_euid(peer) }),
                  xpc_connection_set_peer_code_signing_requirement(peer, requirement) == 0 else {
                xpc_connection_cancel(peer)
                return
            }
            let attachment = DisplayAttachment(peer: peer, host: host)
            Self.listen(peer) { event in
                attachment.receive(event)
            }
        }
        host.displayListener = self
    }

    private static func peerRequirement() -> String? {
        var code: SecCode?
        var file: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &file) == errSecSuccess, let file,
              SecCodeCopySigningInformation(file, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let info = info as? [String: Any], let flags = info[kSecCodeInfoFlags as String] as? UInt32 else { return nil }
        return requirement(for: .current, teamID: info[kSecCodeInfoTeamIdentifier as String] as? String,
                           adHoc: SecCodeSignatureFlags(rawValue: flags).contains(.adhoc))
    }

    nonisolated static func requirement(for identity: AppIdentity, teamID: String?, adHoc: Bool) -> String? {
        let identifier = #"identifier "\#(identity.bundleIdentifier)""#
        // Without a certificate the development build is signed ad hoc. XPC still checks
        // signature validity and the dev identifier, but there is no team to authenticate.
        if adHoc { return identity == .development && teamID == nil ? identifier : nil }
        guard let teamID, !teamID.isEmpty, teamID.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }) else { return nil }
        return #"\#(identifier) and anchor apple generic and certificate leaf[subject.OU] = "\#(teamID)""#
    }

    private static func listen(_ connection: xpc_connection_t, handle: @escaping @MainActor (xpc_object_t) -> Void) {
        xpc_connection_set_target_queue(connection, .main)
        xpc_connection_set_event_handler(connection) { event in
            // XPC delivers directly to the main queue. The object never crosses a queue boundary.
            nonisolated(unsafe) let message = event
            MainActor.assumeIsolated { handle(message) }
        }
        xpc_connection_activate(connection)
    }

    nonisolated static func accepts(peerUID: () -> uid_t) -> Bool {
        peerUID() == geteuid()
    }
}
