import Foundation
import SwiftVMProtocol

/// What `list --json` and `info --json` print: the control protocol's summaries, whose fields already have
/// to keep their names and meaning for older tools. What goes wrong is said on stderr, as without `--json`.
enum MachineJSON {
    struct Listing: Encodable {
        let machines: [MachineSummary]
        let creations: [CreationSummary]

        init(_ response: ControlResponse) {
            machines = response.machines
            // Missing from an app that is too old to tell.
            creations = response.creations ?? []
        }
    }

    /// Whether `--json` follows the command's other arguments, of which there are `count`. `nil` when it is
    /// anywhere else: ignoring it would hand a script the text meant for people.
    static func isRequested(in arguments: [String], after count: Int) -> Bool? {
        guard let index = arguments.firstIndex(of: "--json") else { return false }
        return index == count && arguments.count == count + 1 ? true : nil
    }

    static func text(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    static func show(_ value: some Encodable) {
        do {
            try write(value, to: STDOUT_FILENO)
        } catch {
            fail(error.localizedDescription)
        }
    }

    /// Not with `print`, which doesn't say when it couldn't write.
    static func write(_ value: some Encodable, to descriptor: Int32) throws {
        try ControlSocket.writeLine(Data(text(value).utf8), to: descriptor)
    }
}
