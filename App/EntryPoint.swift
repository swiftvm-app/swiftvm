import GuestChannel
import SwiftUI
import SwiftVMProtocol

/// Where the program starts: as the app, unless it was started outside of one.
@main
enum EntryPoint {
    static func main() {
        DevelopmentLauncher.handOverUnlessInAnApp()
        SwiftVMApp.main()
    }

    static func cannotOpenLibrary(_ error: any Error) -> Never {
        let title = "\(AppIdentity.current.name) can't open its data folder."
        let folder = (ControlPaths.applicationSupport.path as NSString).abbreviatingWithTildeInPath
        // Launch Services starts the app through launchd. A direct caller needs a failure status
        // without waiting for someone to dismiss a dialog.
        if getppid() == 1 {
            NSApplication.shared.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = "\(error.localizedDescription)\n\n\(folder)"
            alert.addButton(withTitle: "Quit")
            alert.runModal()
        } else {
            let reason = ShownText.line(error.localizedDescription, limit: 500)
            FileHandle.standardError.write(Data("\(title) \(reason) (\(ShownText.line(folder, limit: 500)))\n".utf8))
        }
        exit(1)
    }
}
