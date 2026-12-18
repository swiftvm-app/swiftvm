import Foundation

/// A creation keeps its own identity when it succeeds and a machine takes its place.
public struct CreationSnapshot: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let name: String
    public let os: GuestOS
    public let status: String
    public let fraction: Double?
    public let errorMessage: String?
    public let machineID: UUID?

    private enum CodingKeys: String, CodingKey {
        case id, name, os, status, fraction, errorMessage, machineID
    }

    public init(id: UUID, name: String, os: GuestOS, status: String, fraction: Double?, errorMessage: String?, machineID: UUID?) {
        self.id = id
        self.name = name
        self.os = os
        self.status = status
        self.fraction = fraction
        self.errorMessage = errorMessage
        self.machineID = machineID
    }
}
