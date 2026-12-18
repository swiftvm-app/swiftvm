import Foundation

/// A machine as it was when it was saved, kept to make new machines from: its disks, its firmware and
/// its settings.
///
/// A template is a package of its own, `<name>.swiftvmtemplate`, in the folder for templates. The files
/// in it are those a copy of a machine is made of, under the names they have in a machine's bundle. It
/// never runs, so nothing in it changes after it was saved, and every machine made from it starts out
/// the same.
public struct VMTemplate: Codable, Sendable, Hashable, Identifiable {
    public static let pathExtension = "swiftvmtemplate"

    public var id: UUID
    public var name: String
    public var createdAt: Date
    /// The configuration of the machine it was saved from, as it was then.
    public var configuration: VMConfiguration

    public init(id: UUID = UUID(), name: String, createdAt: Date = Date(), configuration: VMConfiguration) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.configuration = configuration
    }

    /// The configuration of a new machine made from the template: the template's hardware and disks under
    /// an identity of its own, as for the copy of a machine (``VMConfiguration/duplicated(name:sshAlias:)``).
    ///
    /// - Parameters:
    ///   - cpuCount: Its processors. `nil` is as many as the template has.
    ///   - memorySize: Its memory in bytes. `nil` is as much as the template has.
    ///   - diskCapacity: The size its disk is grown to, in bytes. A disk can't shrink, so less than the
    ///     template's leaves the size as it is.
    public func machineConfiguration(
        name: String, sshAlias: String, cpuCount: Int? = nil, memorySize: UInt64? = nil, diskCapacity: UInt64? = nil
    ) -> VMConfiguration {
        var machine = configuration.duplicated(name: name, sshAlias: sshAlias)
        if let cpuCount {
            machine.cpuCount = cpuCount
        }
        if let memorySize {
            machine.memorySize = memorySize
        }
        if let diskCapacity, let disk = machine.disks.first, diskCapacity > disk.capacity {
            machine.disks[0].capacity = diskCapacity
        }
        return machine
    }
}
