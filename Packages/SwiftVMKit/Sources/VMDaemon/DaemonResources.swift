import Foundation
import Installers
import QEMUEngine
import VMCore

extension MachineHost {
    /// Both the app's link and a link on PATH lead to the same host bundle. A tool built on its
    /// own has its helpers and resources beside it.
    public static func forDaemon(program: URL? = Bundle.main.executableURL) throws -> MachineHost {
        guard let program else {
            throw VMError.invalidConfiguration("Couldn't find this tool's own path.")
        }
        let directory = program.resolvingSymlinksInPath().deletingLastPathComponent()
        let contents = directory.deletingLastPathComponent()
        let host = directory.lastPathComponent == "MacOS" && contents.lastPathComponent == "Contents"
            ? Bundle(url: contents.deletingLastPathComponent()) : nil
        let helpers = host == nil ? directory : contents.appending(path: "Helpers")
        func resource(_ path: String) -> URL {
            if let resources = host?.resourceURL { return resources.appending(path: path) }
            let adjacent = directory.appending(path: path)
            if directory.lastPathComponent == "Helpers", contents.lastPathComponent == "Contents",
               !FileManager.default.fileExists(atPath: adjacent.path) {
                return contents.appending(path: "Resources").appending(path: path)
            }
            return adjacent
        }

        let installers = resource("SwiftVMKit_Installers.bundle")
        guard let bundle = Bundle(url: installers) else {
            throw LinuxGuestAgent.AgentError.missingResource(installers.path)
        }
        let data = resource("QEMU/share")
        InstallerResources.use(bundle: bundle, qemuData: data)
        let qemu = if let host {
            QEMUInstallation.inApp(host)
        } else {
            QEMUInstallation.installed(in: helpers.appending(path: "QEMU"), dataDirectory: data)
        }
        return try MachineHost(qemuInstallation: qemu, guestAgentProgram: helpers.appending(path: "swiftvm-agent"))
    }
}
