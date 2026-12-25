import AgentControl
import CoreGraphics
import GuestChannel

/// What a macOS guest's screen asks for next on the way to an access being allowed there, read off a
/// picture of it. Which questions macOS puts, and in what order, differs between its versions, so
/// nothing here counts on having seen the one before.
nonisolated enum MacAccessScreen {
    enum Step: Equatable {
        case click(CGPoint)
        case enterPassword
        /// The panel for choosing a program is open.
        case choosePath
        /// What the program will be able to do is listed, and nothing in sight is left to acknowledge.
        /// The button answers only once all of it is.
        case confirm(CGPoint)
        /// The page is up and doesn't list the program: the button that adds one is here.
        case add(CGPoint)
        case wait
    }

    /// How far the button under a list is from the window's left edge, and below the middle of the last
    /// line above it, in points.
    static let addInset = 262.0
    static let addDrop = 33.0
    /// Where the window's sidebar ends, and how far down its title reaches, in points.
    static let sidebarWidth = 231.0
    static let titleHeight = 60.0

    /// Everything is in the display's pixels.
    static func next(
        for access: GuestJob.Permission.Access, lines: [ScreenText.Line], window: CGRect, scale: Double
    ) -> Step {
        let read = lines.map { (text: ScreenText.letters(of: $0.text), frame: $0.frame) }
        let name = ScreenText.letters(of: MacGuestTools.listedName)
        // A question about another program is for the person at the screen.
        let isOurs = read.contains { $0.text.contains(name) }
        func line(_ texts: String...) -> CGRect? { read.first { texts.contains($0.text) }?.frame }
        func says(_ text: String) -> Bool { read.contains { $0.text.contains(text) } }
        func click(_ frame: CGRect) -> Step { .click(CGPoint(x: frame.midX, y: frame.midY)) }

        if line("modifysettings") != nil { return .enterPassword }
        if isOurs {
            // What the system says by itself, over whatever else is there.
            if says("wouldliketorecord"), let button = line("opensystemsettings") { return click(button) }
            if says("bypassthesystemprivate"), let button = line("allow") { return click(button) }
            if let button = line("overridesystemprotections", "bypasssystemprotections") { return click(button) }
            if says("reviewwhatthisappwillbeableto") {
                if let button = line("ok") { return click(button) }
                if let button = line("allowsystemappprotectionoverride", "turnonfulldiskaccess") {
                    return .confirm(CGPoint(x: button.midX, y: button.midY))
                }
                return .wait
            }
        }
        if line("cancel") != nil, line("add") != nil, line("favorites", "recents") != nil { return .choosePath }
        if let choose = line("chooseapp") {
            let listed = read.first { $0.text == name && $0.frame.minY > choose.maxY && $0.frame.minY < choose.maxY + 100 * scale }
            return click(listed?.frame ?? choose)
        }

        let content = lines.filter { window.contains($0.frame) && $0.frame.minX >= window.minX + sidebarWidth * scale }
        if let index = ScreenText.matchingLine(MacGuestTools.listedName, among: content.map(\.text)) {
            guard let place = MacGuestTools.switchPlace(onLine: content[index].frame, of: window, scale: scale) else { return .wait }
            return .click(CGPoint(x: place.x, y: place.y))
        }
        func isTitled(_ title: String) -> Bool {
            content.contains { ScreenText.letters(of: $0.text) == title && $0.frame.midY < window.minY + titleHeight * scale }
        }
        // Some versions open the page that leads to the list, and not the list.
        if access == .fullDiskAccess, isTitled("privacysecurity"),
           let row = content.first(where: { ScreenText.letters(of: $0.text) == "fulldiskaccess" }) {
            return click(row.frame)
        }
        // Asking has put the guest tools on the list for recording the screen, which has another list
        // below it: a button found from the bottom would be that one's.
        let title = switch access {
        case .accessibility: "systemappprotectionoverride"
        case .fullDiskAccess: "fulldiskaccess"
        case .screenRecording: ""
        }
        // The buttons under the list are sometimes read as text themselves, without a letter in it.
        let written = content.filter { !ScreenText.letters(of: $0.text).isEmpty }
        guard isTitled(title), let last = written.map(\.frame.midY).max() else { return .wait }
        let add = CGPoint(x: window.minX + addInset * scale, y: last + addDrop * scale)
        return window.contains(add) ? .add(add) : .wait
    }
}
