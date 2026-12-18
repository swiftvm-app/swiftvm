import AppKit

struct DisplayWindow: Identifiable {
    let id: Int64
    var title = ""
    let x: Int
    let y: Int
    let width: Int
    let height: Int
    var isPopup = false
    var isMaximized = false
    var isResizable = false
    var isFocused = false
}

struct DisplayWindowList {
    let width: Int
    let height: Int
    let windows: [DisplayWindow]
}

/// The same window management works with a local display and an attached display.
protocol SeamlessDisplay: AnyObject {
    var windowList: DisplayWindowList? { get }
    func begin(_ session: SeamlessSession)
    func finish()
    func afterDisplayUpdate(_ body: @escaping @MainActor () -> Void)
    func makeWindow(for id: Int64) -> SeamlessWindow?
    func requestDisplaySize(width: Int, height: Int, scale: Double)
    func activate(_ id: Int64)
    func move(_ id: Int64, to origin: (x: Int, y: Int))
    func resize(_ id: Int64, to frame: (x: Int, y: Int, width: Int, height: Int))
    func pressStart()
    func pressEscape()
}
