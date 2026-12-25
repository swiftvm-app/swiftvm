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

    /// Where to click to answer what the system asks by itself about the guest tools, over whatever else is
    /// there. It has no window the guest tools could name, so the program, the question and the button have
    /// to sit as they do in one dialog. Everything is in the display's pixels.
    static func answerToPrompt(lines: [ScreenText.Line], scale: Double) -> CGPoint? {
        let read = lines.map { (text: ScreenText.letters(of: $0.text), frame: $0.frame) }
        let name = ScreenText.letters(of: MacGuestTools.listedName)
        // The sentence has to begin with the guest tools' name: another program's may hold it too.
        let subjects = [name + "wouldliketorecord", name + "isrequestingto"]
        for (question, answer) in [("wouldliketorecord", "opensystemsettings"), ("bypassthesystemprivate", "allow")] {
            guard let asks = read.first(where: { $0.text.contains(question) })?.frame,
                  read.contains(where: {
                      line in subjects.contains { line.text.hasPrefix($0) } && abs(line.frame.midX - asks.midX) < 100 * scale
                          && (0...30 * scale).contains(asks.midY - line.frame.midY)
                  }),
                  let button = read.first(where: {
                      $0.text == answer && abs($0.frame.midX - asks.midX) < 180 * scale
                          && (0...260 * scale).contains($0.frame.midY - asks.midY)
                  })?.frame
            else { continue }
            return CGPoint(x: button.midX, y: button.midY)
        }
        return nil
    }

    /// Everything is in the display's pixels. `sheet` is what System Settings has in front of its
    /// window: its questions are answered there and nowhere else, so that no other program's words on
    /// the screen get an answer, or the password.
    static func next(
        for access: GuestJob.Permission.Access, lines: [ScreenText.Line], window: CGRect, sheet: CGRect?, scale: Double
    ) -> Step {
        let read = lines.map { (text: ScreenText.letters(of: $0.text), frame: $0.frame) }
        let name = ScreenText.letters(of: MacGuestTools.listedName)
        func line(_ texts: String...) -> CGRect? { read.first { texts.contains($0.text) }?.frame }
        func click(_ frame: CGRect) -> Step { .click(CGPoint(x: frame.midX, y: frame.midY)) }

        let asked = read.filter { sheet?.contains($0.frame) == true }
        func inSheet(_ texts: String...) -> CGRect? { asked.first { texts.contains($0.text) }?.frame }
        if inSheet("modifysettings") != nil, asked.contains(where: { $0.text.contains("privacysecurity") }) {
            return .enterPassword
        }
        if asked.contains(where: { $0.text.contains(name) }) {
            if let button = inSheet("overridesystemprotections", "bypasssystemprotections") { return click(button) }
            if asked.contains(where: { $0.text.contains("reviewwhatthisappwillbeableto") }) {
                if let button = inSheet("ok") { return click(button) }
                if let button = inSheet("allowsystemappprotectionoverride", "turnonfulldiskaccess") {
                    return .confirm(CGPoint(x: button.midX, y: button.midY))
                }
                return .wait
            }
        }
        if let button = answerToPrompt(lines: lines, scale: scale) { return .click(button) }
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
