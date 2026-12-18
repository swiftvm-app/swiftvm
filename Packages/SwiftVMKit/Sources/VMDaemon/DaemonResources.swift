import Foundation
import Installers
import QEMUEngine
import VMCore

extension MachineHost {
    /// A link on PATH leads to the installed tool. In the app, code lives beside the tool in
    /// Contents/Helpers, but the firmware, drivers and installer bundle live in Contents/Resources.
    static func forDaemon() throws -> MachineHost {
        guard let program = Bundle.main.executableURL else {
            throw VMError.invalidConfiguration("Couldn't find this tool's own path.")
        }
        let directory = program.resolvingSymlinksInPath().deletingLastPathComponent()
        func resource(_ path: String) -> URL {
            let adjacent = directory.appending(path: path)
            if directory.lastPathComponent == "Helpers", directory.deletingLastPathComponent().lastPathComponent == "Contents",
               !FileManager.default.fileExists(atPath: adjacent.path) {
                return directory.deletingLastPathComponent().appending(path: "Resources").appending(path: path)
            }
            return adjacent
        }

        let installers = resource("SwiftVMKit_Installers.bundle")
        guard let bundle = Bundle(url: installers) else {
            throw LinuxGuestAgent.AgentError.missingResource(installers.path)
        }
        let data = resource("QEMU/share")
        InstallerResources.use(bundle: bundle, qemuData: data)
        return try MachineHost(
            qemuInstallation: QEMUInstallation.installed(in: directory.appending(path: "QEMU"), dataDirectory: data),
            guestAgentProgram: directory.appending(path: "swiftvm-agent")
        )
    }
}
