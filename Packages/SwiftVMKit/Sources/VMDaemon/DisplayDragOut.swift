import Foundation
import SwiftVMProtocol
import VMCore
import XPC

/// Drags in a guest that may leave it for the Mac, which the app drags on as its own, and the copies of
/// their files that the app asks for as its drag begins.
@MainActor
final class DisplayDragOut {
    private typealias Key = DisplayMessage

    /// The drag the guest watches for, or the last it did.
    private var current: FileDragOut?
    /// The last drag whose files the Mac dragged on, which are copied out as the app asks for them.
    private var handedOver: FileDragOut?

    /// - Parameters:
    ///   - isDropping: Whether files dragged in from the Mac hold the guest's pointer, which is then theirs.
    ///   - input: Has the guest's pointer or left mouse button do something.
    ///   - reply: Sends a message to the app.
    func receive(
        _ message: xpc_object_t, for machine: VirtualMachine, isDropping: Bool,
        input: @escaping (FileDrop.Input) -> Void, reply: @escaping (xpc_object_t) -> Void
    ) {
        let request = xpc_dictionary_get_int64(message, Key.request)
        switch xpc_dictionary_get_string(message, Key.action).map({ String(cString: $0) }) {
        case "catch":
            // The guest's pointer is the drop's until its files are there.
            guard !isDropping else { return }
            current?.cancel()
            let drag = FileDragOut(machine: machine, input: input)
            let transferID = UUID()
            drag.onProgress = { [weak machine] progress in
                machine?.setFileTransfer(progress, id: transferID)
            }
            current = drag
            Task {
                // No files at all say that the guest won't watch.
                if await !drag.start(caught: { reply(Self.dragged($0, for: request)) }) { reply(Self.dragged([], for: request)) }
            }
        case "hand-over":
            let x = xpc_dictionary_get_double(message, Key.x)
            let y = xpc_dictionary_get_double(message, Key.y)
            guard let current, x.isFinite, y.isFinite else { return }
            current.handOver(at: CGPoint(x: x, y: y))
            handedOver = current
        case "cancel":
            current?.cancel()
        case "abandon":
            handedOver?.abandon()
        case "copy":
            let answer = displayMessage(Key.draggedOutCopy)
            xpc_dictionary_set_int64(answer, Key.request, request)
            guard let handedOver, let path = xpc_dictionary_get_string(message, Key.path).map({ String(cString: $0) }) else {
                // A display attached anew has dragged nothing out, and the promise is still owed an answer.
                xpc_dictionary_set_string(answer, Key.error, "The files are no longer being dragged out of “\(machine.name)”.")
                return reply(answer)
            }
            Task {
                do {
                    xpc_dictionary_set_string(answer, Key.path, try await handedOver.copy(path).path)
                } catch {
                    xpc_dictionary_set_string(answer, Key.error, error.localizedDescription)
                    // Nobody waits for the copy of a drag that nothing took.
                    if !handedOver.isAbandoned {
                        machine.lastError = VMErrorInfo(title: "Couldn't copy the files out of “\(machine.name)”", message: error.localizedDescription)
                    }
                }
                reply(answer)
            }
        default:
            break
        }
    }

    /// The app that the drags were for is gone: a drag the Mac hasn't taken over stays the guest's. One it
    /// has may have been dropped already, and its copies are left for the app to move or the sweep.
    func end() {
        current?.cancel()
    }

    private static func dragged(_ items: [(path: String, name: String, copy: URL)], for request: Int64) -> xpc_object_t {
        let answer = displayMessage(Key.draggedOut)
        xpc_dictionary_set_int64(answer, Key.request, request)
        xpc_dictionary_set_value(answer, Key.paths, strings(items.map(\.path)))
        xpc_dictionary_set_value(answer, Key.names, strings(items.map(\.name)))
        xpc_dictionary_set_value(answer, Key.copies, strings(items.map(\.copy.path)))
        return answer
    }

    private static func strings(_ values: [String]) -> xpc_object_t {
        let array = xpc_array_create_empty()
        for value in values { xpc_array_set_string(array, XPC_ARRAY_APPEND, value) }
        return array
    }
}
