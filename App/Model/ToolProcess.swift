import Foundation

/// Runs the bundled CLI or the administrator prompt on the caller's background thread.
nonisolated enum ToolProcess {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func run(_ url: URL, _ arguments: [String]) throws {
        let tool = Process()
        tool.executableURL = url
        tool.arguments = arguments
        let errors = Pipe()
        tool.standardError = errors
        try tool.run()
        let data = errors.fileHandleForReading.readDataToEndOfFile()
        tool.waitUntilExit()
        guard tool.terminationStatus == 0 else {
            let reason = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure(message: reason.isEmpty ? "\(url.lastPathComponent) exited with status \(tool.terminationStatus)." : reason)
        }
    }
}
