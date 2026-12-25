import AppKit
import GuestChannel

/// The `swiftvm-agent` program: what it does for each way of calling it.
public enum AgentCommand {
    static let usage = """
        Usage: swiftvm-agent daemon      serve the SwiftVM app (as root, in a virtual machine; started by launchd)
               swiftvm-agent session     share the clipboard of the user who is logged in, tell the SwiftVM
                                         app what is on their screen, and drag in files from the Mac
                                         (started by launchd)
               swiftvm-agent run-as <account> [--in-session] -- <command> [arguments]
                                         run a command as an account of this system (started by the daemon)
               swiftvm-agent access <check|ask> <access>
                                         say whether macOS allows an access (started by the session)
               swiftvm-agent dismiss-setup-notifications
                                         dismiss background-activity and extension notices after setup
               swiftvm-agent --version
        """

    /// Runs the program and returns its exit status. The two modes that serve never return.
    public static func run(_ arguments: [String]) -> Int32 {
        switch arguments {
        case ["--version"]:
            print(GuestProtocol.macAgentVersion)
            return 0
        case [SetupNotifications.mode]:
            return SetupNotifications.run()
        case ["daemon"]:
            // A line that the other side has dropped must not end this process.
            signal(SIGPIPE, SIG_IGN)
            let daemon = AgentDaemon(system: MacSystem(), queue: .main)
            daemon.listen()
            withExtendedLifetime(daemon) { dispatchMain() }
        case ["session"]:
            signal(SIGPIPE, SIG_IGN)
            // A drag of files from the Mac takes AppKit's events, which only its run loop delivers. The
            // agent has no window but while one begins, and no Dock icon or menu.
            MainActor.assumeIsolated {
                let application = NSApplication.shared
                application.setActivationPolicy(.accessory)
                let session = SessionAgent(pasteboard: SystemPasteboard(), queue: .main, desktop: MacDesktop(), drops: DropSource(), catcher: DragCatcher())
                session.start()
                withExtendedLifetime(session) { application.run() }
            }
            return 0
        case _ where arguments.first == RunAs.mode:
            return RunAs.run(Array(arguments.dropFirst()))
        case _ where arguments.first == MacAccess.mode:
            return MacAccess.answer(Array(arguments.dropFirst()))
        default:
            FileHandle.standardError.write(Data((usage + "\n").utf8))
            return 64
        }
    }
}
