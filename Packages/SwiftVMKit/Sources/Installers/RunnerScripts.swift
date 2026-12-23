import Foundation
import SwiftVMProtocol

/// The scripts that run GitHub's runner in a copy, and hold its job until SwiftVM says that it may run.
public enum RunnerScripts {
    public static func files(for family: GuestFamily) throws -> [URL] {
        let kind = family == .windows ? "ps1" : "sh"
        return try ["runner-prepare", "runner-start", "runner-hold", "runner-job-started"].map { name in
            guard let url = InstallerResources.bundle.url(forResource: name, withExtension: kind) else {
                throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: "\(name).\(kind)"])
            }
            return url
        }
    }
}
