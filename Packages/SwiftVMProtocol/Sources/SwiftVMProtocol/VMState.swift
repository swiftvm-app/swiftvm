import Foundation

/// Lifecycle state observed by this controller. It is not proof of package ownership or native release.
public enum VMState: String, Codable, Sendable, Hashable {
    case stopped
    case starting
    case running
    /// Paused in memory; still holds host RAM.
    case paused
    /// Writing guest state to disk.
    case suspending
    /// State saved to disk. Native teardown is checked separately before the package can be reused.
    case suspended
    /// Loading saved state back into memory.
    case restoring
    case stopping

    /// The machine currently owns a running or paused guest.
    public var isActive: Bool {
        switch self {
        case .stopped, .suspended: false
        default: true
        }
    }

    public var isTransitioning: Bool {
        switch self {
        case .starting, .suspending, .restoring, .stopping: true
        default: false
        }
    }
}

/// Work on a machine's files during which it can't be started, stopped or changed.
public enum VMActivity: String, Codable, Sendable, Hashable {
    case takingSnapshot
    case reverting
    case duplicating
    case resizingDisk
    /// Its disk is being written out in another format, compressed or not.
    case convertingDisk
    /// Its bundle is on its way to another folder, which takes a while when that is on another disk.
    case moving
    /// Its disks and firmware are being copied into a template, which takes a while when the templates
    /// are kept on another disk.
    case savingTemplate

    public var label: String {
        switch self {
        case .takingSnapshot: "Taking Snapshot"
        case .reverting: "Reverting"
        case .duplicating: "Duplicating"
        case .resizingDisk: "Resizing Disk"
        case .convertingDisk: "Converting Disk"
        case .moving: "Moving"
        case .savingTemplate: "Saving Template"
        }
    }
}
