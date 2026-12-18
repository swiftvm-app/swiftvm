import AppKit

/// The layer and the pointer use the same fitted rectangle. AppKit counts up from the
/// bottom of the view, while guest pixels count down from the top of the desktop.
nonisolated struct DisplayMapping: Equatable {
    let pixels: CGRect
    let frame: CGRect
    let pointsPerPixel: CGFloat

    init?(pixels: CGRect, bounds: CGRect) {
        guard !pixels.isEmpty, !bounds.isEmpty else { return nil }
        self.pixels = pixels
        pointsPerPixel = min(bounds.width / pixels.width, bounds.height / pixels.height)
        let width = pixels.width * pointsPerPixel, height = pixels.height * pointsPerPixel
        frame = CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
    }

    func pixel(at point: CGPoint) -> CGPoint {
        let x = (point.x - frame.minX) / pointsPerPixel
        let y = (frame.maxY - point.y) / pointsPerPixel
        return CGPoint(
            x: pixels.minX + min(max(0, floor(x)), pixels.width - 1),
            y: pixels.minY + min(max(0, floor(y)), pixels.height - 1)
        )
    }
}
