import Foundation

/// A size of a guest's display, in pixels, and how many of them there are to a point of the window it
/// is shown in.
public struct DisplayPixels: Codable, Sendable, Hashable {
    public var width: Int
    public var height: Int
    public var scale: Double

    private enum CodingKeys: String, CodingKey {
        case width, height, scale
    }

    public init(width: Int, height: Int, scale: Double) {
        self.width = width
        self.height = height
        self.scale = scale
    }
}
