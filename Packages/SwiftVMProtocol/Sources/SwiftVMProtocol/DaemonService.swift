import CryptoKit
import Foundation

/// A development copy and each custom data folder have their own launchd job and Mach service.
public struct DaemonService: Sendable {
    public let directory: URL
    public let customHome: Bool
    public let label: String
    public var display: String { "\(label).display" }

    public init(identity: AppIdentity = .current, environment: [String: String] = ProcessInfo.processInfo.environment) {
        directory = ControlPaths.applicationSupport(for: identity, environment: environment)
        customHome = environment[ControlPaths.homeEnvironmentKey]?.isEmpty == false
        if customHome {
            let hash = SHA256.hash(data: Data(directory.path.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
            label = "\(identity.hostBundleIdentifier).home-\(hash)"
        } else {
            label = identity.hostBundleIdentifier
        }
    }
}
