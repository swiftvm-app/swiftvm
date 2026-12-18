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
