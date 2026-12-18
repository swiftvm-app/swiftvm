/// The host's answer to an optional handshake on the control socket.
public struct ProtocolHello: Codable, Sendable, Equatable {
    /// Control and display share one major version. Add fields, requests and events freely.
    /// Readers ignore unknown fields and events. Bump only for a change an old reader would
    /// misread, which the compatibility rules forbid.
    public static let currentVersion = 1
    public static let openWindow = "openWindow"
    public static let appQuit = "appQuit"

    public let protocolVersion: Int
    public let oldestClientVersion: Int
    public let programVersion: String
    public let features: [String]

    public init(programVersion: String, features: [String]) {
        protocolVersion = Self.currentVersion
        oldestClientVersion = Self.currentVersion
        self.programVersion = programVersion
        self.features = features
    }

    /// A client checks the host's range and feature list before using a request or display.
    public func offers(_ feature: String) -> Bool {
        oldestClientVersion <= Self.currentVersion && Self.currentVersion <= protocolVersion && features.contains(feature)
    }
}

extension ControlRequest {
    public static func hello(name: String, features: [String]? = nil) -> Self {
        var request = Self(command: .hello, name: name)
        request.protocolVersion = ProtocolHello.currentVersion
        request.features = features
        return request
    }
}
