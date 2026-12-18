import Foundation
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

    init(service: String, host: MachineHost) {
        listener = xpc_connection_create_mach_service(service, .main, UInt64(XPC_CONNECTION_MACH_SERVICE_LISTENER))
        Self.listen(listener) { peer in
            // A foreground daemon has no launchd job to register its Mach service.
            if xpc_get_type(peer) == XPC_TYPE_ERROR {
                host.displayListener = nil
                return
            }
            guard xpc_get_type(peer) == XPC_TYPE_CONNECTION else { return }
            // XPC gets the effective UID from the peer's audit token, independently of its messages.
            guard Self.accepts(peerUID: { xpc_connection_get_euid(peer) }) else {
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
