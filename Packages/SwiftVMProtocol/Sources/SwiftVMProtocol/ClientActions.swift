import Foundation

extension ControlRequest {
    /// The app has confirmed the decision with the user. The daemon stays available to other clients.
    public enum QuitDecision: String, Codable, Sendable {
        case suspend, shutDown, leaveRunning
    }

    /// Only fields edited by the user travel back to the host. A snapshot can be out of date and
    /// leaves out the path of the machine's private key.
    public struct ConfigurationChanges: Codable, Sendable, Equatable {
        public var name: String?
        public var cpuCount: Int?
        public var memoryGigabytes: Int?
        public var automaticallyResizes: Bool?
        public var widthInPixels: Int?
        public var heightInPixels: Int?
        public var outputEnabled: Bool?
        public var inputEnabled: Bool?
        public var capturesSystemKeys: Bool?
        public var sshAlias: String?
        public var sshUser: String?
        public var sshPort: UInt16?
        public var tpm: Bool?
        public var secureBoot: Bool?
        public var rosetta: Bool?
        public var nestedVirtualization: Bool?
        public var sharesClipboard: Bool?
        public var allowsAutomation: Bool?
        /// An empty identifier selects the shared network.
        public var bridgedInterfaceIdentifier: String?
        public var macAddress: String?
        /// The device number for a present device, or the vendor:product rule to remove.
        public var usbDevice: String?
        public var connectsAutomatically: Bool?

        public init() {}
    }
}
