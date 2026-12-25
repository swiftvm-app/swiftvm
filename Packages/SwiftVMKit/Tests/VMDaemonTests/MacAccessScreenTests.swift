import AgentControl
import CoreGraphics
import GuestChannel
import Testing
@testable import VMDaemon

struct MacAccessScreenTests {
    /// The settings' window on a screen of two pixels to the point, as the guest says where it is.
    private let window = CGRect(x: 542, y: 120, width: 1476, height: 1260)

    private func line(_ text: String, x: Double = 1140, y: Double = 700) -> ScreenText.Line {
        .init(text: text, frame: CGRect(x: x, y: y, width: 200, height: 26))
    }

    /// What the settings put in front of their window for a question.
    private let sheet = CGRect(x: 740, y: 224, width: 1080, height: 1156)

    private func next(_ lines: [ScreenText.Line], access: GuestJob.Permission.Access = .accessibility) -> MacAccessScreen.Step {
        MacAccessScreen.next(for: access, lines: lines, window: window, sheet: sheet, scale: 2)
    }

    @Test func acknowledgesOnlyWhatIsAskedAboutTheGuestTools() {
        let question = [line("To continue, review what this app will be able to do.", y: 560), line("OK", x: 1600, y: 700)]
        #expect(next(question + [line("your data from “swiftvm-agent”.", y: 520)]) == .click(CGPoint(x: 1700, y: 713)))
        #expect(next(question + [line("your data from “Terminal”.", y: 520)]) == .wait)
    }

    @Test func confirmsOnceNothingIsLeftToAcknowledge() {
        let lines = [
            line("your data from \"swiftvm-agent\"."), line("To continue, review what this app will be able to do."),
            line("Turn On Full Disk Access", x: 800, y: 1300),
        ]
        #expect(next(lines, access: .fullDiskAccess) == .confirm(CGPoint(x: 900, y: 1313)))
    }

    @Test func givesThePasswordWhereItIsAsked() {
        // The question's own words name what the buttons before it say.
        let lines = [line("Allow “swiftvm-agent” to"), line("apps? Privacy & Security is"), line("Modify Settings")]
        #expect(next(lines) == .enterPassword)
        // Another program's window that says the same, with no sheet of the settings around it.
        #expect(MacAccessScreen.next(for: .accessibility, lines: lines, window: window, sheet: nil, scale: 2) == .wait)
    }

    @Test func allowsOnlyTheDialogThatNamesTheGuestTools() {
        let asks = line("bypass the system private", x: 1064, y: 500)
        let allow = line("Allow", x: 1180, y: 860)
        let ours = [line("“swiftvm-agent” is requesting to", x: 1064, y: 462), asks, allow]
        #expect(MacAccessScreen.answerToPrompt(lines: ours, scale: 2) == CGPoint(x: 1280, y: 873))
        // The name is on the screen, but in a list behind another program's question.
        let another = [line("“Zoom” is requesting to", x: 1064, y: 462), line("swiftvm-agent", x: 1100, y: 1200), asks, allow]
        #expect(MacAccessScreen.answerToPrompt(lines: another, scale: 2) == nil)
        let namesake = [line("“not-swiftvm-agent” is requesting to", x: 1064, y: 462), asks, allow]
        #expect(MacAccessScreen.answerToPrompt(lines: namesake, scale: 2) == nil)
    }

    @Test func addsTheGuestToolsToAListThatDoesNotNameThem() {
        let title = line("System & App Protection Override", y: 140)
        let empty = line("Apps that can override system and app protections will appear here.", y: 449)
        // Below the last line of the list, at its left end.
        #expect(next([title, empty]) == .add(CGPoint(x: 1066, y: 528)))
        #expect(next([title, empty, line("+ —", x: 1056, y: 515)]) == .add(CGPoint(x: 1066, y: 528)))
        #expect(next([line("Choose App…", y: 580), line("swiftvm-agent", y: 690)]) == .click(CGPoint(x: 1240, y: 703)))
        // The page that only leads to the list names it too, further down.
        let leading = [line("Privacy & Security", y: 140), line("Full Disk Access", y: 540)]
        #expect(next(leading, access: .fullDiskAccess) == .click(CGPoint(x: 1240, y: 553)))
    }
}
