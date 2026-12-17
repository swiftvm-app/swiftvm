import AppKit

/// Whether extra fields are expanded. Raw values preserve the saved preference.
enum NewMachineMode: String {
    case simple = "Simple"
    case advanced = "Advanced"

    /// The forms scroll within the same space when the source changes.
    var formHeight: CGFloat { self == .simple ? 480 : 680 }
}
