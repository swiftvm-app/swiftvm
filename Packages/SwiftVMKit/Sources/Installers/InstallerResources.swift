import Foundation
import Synchronization

/// The daemon supplies its resources once, before the catalog or guest tools are first read.
/// The app and package tests use SwiftPM's bundle.
package enum InstallerResources {
    private static let daemon = Mutex<(bundle: Bundle, qemuData: URL)?>(nil)

    package static func use(bundle: Bundle, qemuData: URL) {
        daemon.withLock { $0 = (bundle, qemuData) }
    }

    static var bundle: Bundle {
        daemon.withLock { $0?.bundle } ?? .module
    }

    static var qemuData: URL? {
        daemon.withLock { $0?.qemuData } ?? Bundle.main.resourceURL?.appending(path: "QEMU/share")
    }
}
