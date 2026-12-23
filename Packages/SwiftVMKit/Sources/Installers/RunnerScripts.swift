import Foundation
import SwiftVMProtocol

/// The scripts that run GitHub's runner in a copy, and hold its job until SwiftVM says that it may run.
public enum RunnerScripts {
    public static func files(for family: GuestFamily) throws -> [URL] {
        try ["runner-prepare", "runner-start", "runner-hold", "runner-job-started"].map { try file($0, for: family) }
    }

    /// Sets up a new machine as the image that jobs run in copies of.
    public static func image(for family: GuestFamily) throws -> URL {
        try file("runner-image-\(family.rawValue.lowercased())", for: family)
    }

    private static func file(_ name: String, for family: GuestFamily) throws -> URL {
        let kind = family == .windows ? "ps1" : "sh"
        guard let url = InstallerResources.bundle.url(forResource: name, withExtension: kind) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: "\(name).\(kind)"])
        }
        return url
    }
}
