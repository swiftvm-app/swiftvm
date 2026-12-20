import Foundation

/// A power-button request that the guest asks someone to confirm on its screen.
/// The ID distinguishes a second request even if the stream coalesces the end of the first.
public struct ShutdownConfirmation: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let interactive: Bool

    public init(id: UUID = UUID(), interactive: Bool) {
        self.id = id
        self.interactive = interactive
    }
}

/// Progress of installing or reinstalling guest tools in a running guest.
public struct GuestToolsProgress: Codable, Sendable, Equatable {
    public let status: String
    public let fraction: Double?

    public init(status: String, fraction: Double? = nil) {
        self.status = status
        self.fraction = fraction
    }
}

/// Progress of files being dragged between this Mac and a guest.
public struct FileTransferProgress: Codable, Sendable, Equatable {
    public enum Direction: String, Codable, Sendable, Equatable {
        case toGuest
        case fromGuest
    }

    public let direction: Direction
    public let itemCount: Int
    public let completedItems: Int
    /// The item's name when a single item is being transferred.
    public let itemName: String?
    public let bytesTransferred: UInt64
    /// Total bytes to transfer when known ahead of time.
    public let totalBytes: UInt64?

    public var fraction: Double? {
        guard let totalBytes, totalBytes > 0 else { return nil }
        return min(max(Double(bytesTransferred) / Double(totalBytes), 0), 1)
    }

    public init(
        direction: Direction, itemCount: Int, completedItems: Int = 0,
        itemName: String? = nil, bytesTransferred: UInt64, totalBytes: UInt64? = nil
    ) {
        self.direction = direction
        self.itemCount = itemCount
        self.completedItems = completedItems
        self.itemName = itemName
        self.bytesTransferred = bytesTransferred
        self.totalBytes = totalBytes
    }
}

/// The state of one machine, including the host and guest facts its controls depend on.
public struct MachineSnapshot: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let bundlePath: String
    public let configuration: VMConfiguration
    public var name: String { configuration.name }
    public let state: VMState
    public let activity: VMActivity?
    public let activityProgress: Double?
    public let snapshots: [VMSnapshot]
    public let usage: ResourceUsage?
    public let allocatedDiskSize: UInt64
    public let diskGrowthNote: String
    public let setupTitle: String?
    public let setupActivity: String?
    public let address: String?
    public let sshCommand: String?
    public let message: VMErrorInfo?
    public let lastError: VMErrorInfo?
    public let notice: VMErrorInfo?
    public let canSuspend: Bool
    public let isRestartPending: Bool
    public let shutdownConfirmation: ShutdownConfirmation?

    public let hasDisplay: Bool
    public let displaySize: DisplayPixels?
    public let wantedDisplaySize: DisplayPixels?
    public let hasStartingDisplaySize: Bool
    public let startsAtDisplaySize: Bool
    public let isDisplaySharp: Bool

    public let offersGuestTools: Bool
    public let isInstallingGuestTools: Bool
    public let guestToolsProgress: GuestToolsProgress?
    public let guestToolsActionTitle: String
    public let guestToolsVersion: String?
    public let fileTransfer: FileTransferProgress?
    public let isLocked: Bool
    public let offersLock: Bool
    public let hasAgentMountedSharedFolders: Bool
    public let canShowGuestWindows: Bool
    public let usbDevices: [USBDevice]
    /// Only active relays, keyed by the forward's UUID string so this is a JSON object.
    public let portForwardStatuses: [String: PortForwardStatus]

    private enum CodingKeys: String, CodingKey {
        case id, bundlePath, configuration, state, activity, activityProgress, snapshots, usage
        case allocatedDiskSize, diskGrowthNote, setupTitle, setupActivity, address, sshCommand
        case message, lastError, notice, canSuspend, isRestartPending, shutdownConfirmation
        case hasDisplay, displaySize, wantedDisplaySize, hasStartingDisplaySize, startsAtDisplaySize, isDisplaySharp
        case offersGuestTools, isInstallingGuestTools, guestToolsProgress, guestToolsActionTitle, guestToolsVersion
        case fileTransfer
        case isLocked, offersLock, hasAgentMountedSharedFolders, canShowGuestWindows, usbDevices, portForwardStatuses
    }

    public init(
        id: UUID, bundlePath: String, configuration: VMConfiguration, state: VMState,
        activity: VMActivity?, activityProgress: Double?, snapshots: [VMSnapshot], usage: ResourceUsage?,
        allocatedDiskSize: UInt64, diskGrowthNote: String, setupTitle: String?, setupActivity: String?,
        address: String?, sshCommand: String?, message: VMErrorInfo?, lastError: VMErrorInfo?, notice: VMErrorInfo?,
        canSuspend: Bool, isRestartPending: Bool, shutdownConfirmation: ShutdownConfirmation? = nil,
        hasDisplay: Bool, displaySize: DisplayPixels?,
        wantedDisplaySize: DisplayPixels?, hasStartingDisplaySize: Bool, startsAtDisplaySize: Bool, isDisplaySharp: Bool,
        offersGuestTools: Bool, isInstallingGuestTools: Bool, guestToolsProgress: GuestToolsProgress? = nil,
        guestToolsActionTitle: String, guestToolsVersion: String?,
        fileTransfer: FileTransferProgress? = nil,
        isLocked: Bool, offersLock: Bool, hasAgentMountedSharedFolders: Bool, canShowGuestWindows: Bool,
        usbDevices: [USBDevice], portForwardStatuses: [String: PortForwardStatus]
    ) {
        self.id = id
        self.bundlePath = bundlePath
        self.configuration = configuration
        self.state = state
        self.activity = activity
        self.activityProgress = activityProgress
        self.snapshots = snapshots
        self.usage = usage
        self.allocatedDiskSize = allocatedDiskSize
        self.diskGrowthNote = diskGrowthNote
        self.setupTitle = setupTitle
        self.setupActivity = setupActivity
        self.address = address
        self.sshCommand = sshCommand
        self.message = message
        self.lastError = lastError
        self.notice = notice
        self.canSuspend = canSuspend
        self.isRestartPending = isRestartPending
        self.shutdownConfirmation = shutdownConfirmation
        self.hasDisplay = hasDisplay
        self.displaySize = displaySize
        self.wantedDisplaySize = wantedDisplaySize
        self.hasStartingDisplaySize = hasStartingDisplaySize
        self.startsAtDisplaySize = startsAtDisplaySize
        self.isDisplaySharp = isDisplaySharp
        self.offersGuestTools = offersGuestTools
        self.isInstallingGuestTools = isInstallingGuestTools
        self.guestToolsProgress = guestToolsProgress
        self.guestToolsActionTitle = guestToolsActionTitle
        self.guestToolsVersion = guestToolsVersion
        self.fileTransfer = fileTransfer
        self.isLocked = isLocked
        self.offersLock = offersLock
        self.hasAgentMountedSharedFolders = hasAgentMountedSharedFolders
        self.canShowGuestWindows = canShowGuestWindows
        self.usbDevices = usbDevices
        self.portForwardStatuses = portForwardStatuses
    }

    public enum PortForwardStatus: Codable, Sendable, Equatable {
        case starting
        case listening
        case failed(String)

        private enum CodingKeys: String, CodingKey {
            case status, reason
        }

        private enum Status: String, Codable {
            case starting, listening, failed
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            switch try c.decode(Status.self, forKey: .status) {
            case .starting: self = .starting
            case .listening: self = .listening
            case .failed: self = .failed(try c.decode(String.self, forKey: .reason))
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .starting: try c.encode(Status.starting, forKey: .status)
            case .listening: try c.encode(Status.listening, forKey: .status)
            case .failed(let reason):
                try c.encode(Status.failed, forKey: .status)
                try c.encode(reason, forKey: .reason)
            }
        }
    }
}
