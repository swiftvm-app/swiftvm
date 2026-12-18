import Foundation

/// What a running machine takes of this Mac, as the process its engine runs it in uses it.
public struct ResourceUsage: Codable, Sendable, Hashable {
    /// Processor time, in percent of one of this Mac's cores, as Activity Monitor counts it: a guest
    /// that keeps two cores busy is at 200.
    public var cpuPercent: Double
    /// This Mac's memory that the process holds: its physical footprint, guest memory included as far
    /// as the guest has touched it.
    public var memoryBytes: UInt64

    private enum CodingKeys: String, CodingKey {
        case cpuPercent, memoryBytes
    }

    public init(cpuPercent: Double, memoryBytes: UInt64) {
        self.cpuPercent = cpuPercent
        self.memoryBytes = memoryBytes
    }
}
