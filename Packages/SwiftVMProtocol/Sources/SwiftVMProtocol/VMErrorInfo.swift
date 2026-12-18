import Foundation

/// Something to tell the user about a specific machine: most often an error, sometimes what is left for
/// them to do.
public struct VMErrorInfo: Codable, Identifiable, Sendable, Hashable {
    public let id: UUID
    public var title: String
    public var message: String
    /// A command from the message that the user is meant to run somewhere else, to offer for copying.
    public var copyableText: String?

    private enum CodingKeys: String, CodingKey {
        case id, title, message, copyableText
    }

    public init(id: UUID = UUID(), title: String, message: String, copyableText: String? = nil) {
        self.id = id
        self.title = title
        self.message = message
        self.copyableText = copyableText
    }
}
