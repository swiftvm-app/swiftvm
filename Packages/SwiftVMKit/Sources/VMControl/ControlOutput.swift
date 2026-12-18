import Foundation
import GuestChannel
import SwiftVMProtocol

extension ControlOutcome {
    /// Everything said, the way a person or a model reads it.
    public var text: String {
        results.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

extension ControlStepResult {
    public var text: String {
        var lines: [String] = []
        if let error { lines.append("\(action.rawValue) failed: \(error)") }
        if let note { lines.append(note) }
        if let look { lines.append(look.text) }
        return lines.joined(separator: "\n")
    }
}

extension ControlLook {
    /// One line about the screen, one about its applications, and one for each element, indented as
    /// they are held by each other.
    public var text: String {
        var lines = ["\(machine)\(system.map { " · \($0)" } ?? "") · screen \(width)x\(height)\(scale > 1 ? " (\(scale == scale.rounded() ? String(Int(scale)) : String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), scale))x)" : "") · look \(sequence)"]
        if !applications.isEmpty {
            lines.append("apps: " + applications.enumerated().map { $0.element == front ? "\($0.element)*" : $0.element }.joined(separator: ", "))
        }
        lines += (notes ?? []).map { "note: \($0)" }
        if let removed {
            let changedNumbers = Set(changed ?? [])
            lines += elements.map { (changedNumbers.contains($0.number) ? "~ " : "+ ") + $0.line(indented: false) }
            lines += removed.map { "- " + $0.line(indented: false) }
            if elements.isEmpty, removed.isEmpty { lines.append("no changes") }
        } else {
            lines += elements.map { $0.line(indented: true) }
            if elements.isEmpty { lines.append("nothing to read: add --image to see the screen") }
        }
        if let omitted, omitted > 0 { lines.append("… \(omitted) more: narrow it with --app, or see them with --all") }
        return lines.joined(separator: "\n")
    }
}

extension ControlElement {
    public func line(indented: Bool) -> String {
        var line = (indented ? String(repeating: " ", count: min(depth, 8)) : "") + "[\(number)] \(role)"
        if let name, !name.isEmpty { line += " \"\(name)\"" }
        if let value, !value.isEmpty { line += " =\"\(value)\"" }
        if let states, !states.isEmpty { line += " " + states.joined(separator: " ") }
        if let id, !id.isEmpty { line += " #\(ShownText.line(id, limit: 240))" }
        if let frame, frame.count == 4 { line += " \(frame[0]),\(frame[1]) \(frame[2])x\(frame[3])" }
        return line
    }
}

/// What the tool exits with: the same whether a call came from a script or from an agent.
public enum ControlExit {
    public static let failed: Int32 = 1
    public static let timedOut: Int32 = 124
    public static let couldNotRun: Int32 = 125

    public static func status(of outcome: ControlOutcome) -> Int32 {
        guard let failure = outcome.failure else { return 0 }
        return failure.timedOut == true ? timedOut : failed
    }
}
