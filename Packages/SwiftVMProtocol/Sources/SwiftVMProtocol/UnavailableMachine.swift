import Foundation

/// A machine that is in the library but can't be used right now.
public struct UnavailableMachine: Codable, Identifiable, Sendable, Hashable {
    public enum Reason: Codable, Sendable, Hashable {
        /// The disk it is kept on isn't connected. With the disk's name, where that is known.
        case diskNotConnected(volumeName: String?)
        /// Its bundle is there but can't be opened, for the reason given.
        case unreadable(String)

        private enum CodingKeys: String, CodingKey {
            case kind, volumeName, message
        }

        private enum Kind: String, Codable {
            case diskNotConnected, unreadable
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            switch try c.decode(Kind.self, forKey: .kind) {
            case .diskNotConnected:
                self = .diskNotConnected(volumeName: try c.decodeIfPresent(String.self, forKey: .volumeName))
            case .unreadable:
                self = .unreadable(try c.decode(String.self, forKey: .message))
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .diskNotConnected(let volumeName):
                try c.encode(Kind.diskNotConnected, forKey: .kind)
                try c.encodeIfPresent(volumeName, forKey: .volumeName)
            case .unreadable(let message):
                try c.encode(Kind.unreadable, forKey: .kind)
                try c.encode(message, forKey: .message)
            }
        }
    }

    /// Where its bundle was when it was last seen.
    public var url: URL
    public var name: String
    public var reason: Reason
    /// What it holds that no other machine may take while it is away.
    public var sshAlias: String?
    public var ipv4Addresses: [String]

    public var id: URL { url }

    private enum CodingKeys: String, CodingKey {
        case url, name, reason, sshAlias, ipv4Addresses
    }

    public init(url: URL, name: String, reason: Reason, sshAlias: String?, ipv4Addresses: [String]) {
        self.url = url
        self.name = name
        self.reason = reason
        self.sshAlias = sshAlias
        self.ipv4Addresses = ipv4Addresses
    }
}

extension UnavailableMachine {
    /// Why it can't be used and what would change that, in a sentence or two.
    public var explanation: String {
        switch reason {
        case .diskNotConnected(let volumeName?):
            "“\(name)” is kept on “\(volumeName)”, which isn't connected. Connect the disk to use it."
        case .diskNotConnected(nil):
            "“\(name)” is kept on a disk that isn't connected. Connect the disk to use it."
        case .unreadable(let reason):
            "“\(name)” can't be opened: \(reason)"
        }
    }
}
