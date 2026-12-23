import Foundation

/// A point in a machine's life that it can go back to: its disks, firmware state and, if it was running,
/// its memory.
///
/// A snapshot lives in the bundle under `snapshots/<id>/` as copies of the machine's files. On APFS a copy
/// shares its blocks with the original, so taking one is instant and only what changes afterwards takes
/// up space.
public struct VMSnapshot: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var name: String
    public var createdAt: Date
    /// The guest was running (or suspended) when the snapshot was taken, and going back to it resumes the
    /// guest where it was instead of booting it.
    public var includesMemory: Bool
    /// The machine's configuration at the time.
    public var configuration: VMConfiguration

    public init(id: UUID = UUID(), name: String, createdAt: Date = Date(), includesMemory: Bool, configuration: VMConfiguration) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.includesMemory = includesMemory
        self.configuration = configuration
    }

    /// `Snapshot 1`, `Snapshot 2`, …: the first that isn't taken.
    public static func defaultName(avoiding existing: [VMSnapshot]) -> String {
        let taken = Set(existing.map { $0.name.lowercased() })
        var number = existing.count + 1
        while taken.contains("snapshot \(number)") {
            number += 1
        }
        return "Snapshot \(number)"
    }
}

extension VMConfiguration {
    /// The configuration to carry on with after going back to `snapshot`.
    ///
    /// The guest gets back the hardware it had, which its saved memory depends on. What belongs to the host
    /// stays as it is now: the machine's name, how it is reached, what is shared with it.
    public func reverted(to snapshot: VMSnapshot) -> VMConfiguration {
        var result = snapshot.configuration
        result.id = id
        result.name = name
        result.createdAt = createdAt
        // A duplicate of a runner's machine brings its snapshots along, and must not become one again.
        result.isRunnerCopy = isRunnerCopy
        result.sharedFolders = sharedFolders
        result.ssh = ssh
        result.keyboard = keyboard
        // Who may drive the guest is decided here and now, not by what was allowed back then.
        result.automation = automation
        // Which of this Mac's USB devices the machine takes by itself.
        result.usb = usb
        result.display.automaticallyResizes = display.automaticallyResizes
        // Whether the clipboard is shared is the host's to say as well. Only a Linux guest that comes
        // back with its memory has to find the device it was saved with, shared or not.
        if os.family == .macOS || !snapshot.includesMemory {
            result.clipboard = clipboard
        }
        // The guest only knows an interface by its MAC address. Addresses and forwarded ports are the host's.
        result.networkInterfaces = snapshot.configuration.networkInterfaces.map { old in
            guard var current = networkInterfaces.first(where: { $0.id == old.id }) else { return old }
            current.macAddress = old.macAddress
            return current
        }
        if !snapshot.includesMemory {
            // A guest that boots doesn't care which drives were plugged in back then.
            result.removableImages = removableImages
        }
        return result
    }
}
