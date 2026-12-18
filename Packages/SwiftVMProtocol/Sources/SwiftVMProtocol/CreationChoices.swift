import Foundation

extension ControlResponse {
    public struct Distribution: Codable, Sendable, Equatable, Identifiable {
        public struct Installer: Codable, Sendable, Equatable {
            public let name: String
            public let url: String

            public init(name: String, url: String) {
                self.name = name
                self.url = url
            }
        }

        public let id: String
        public let distribution: String
        public let name: String
        public let summary: String
        public let hasCloudImage: Bool
        public let installers: [Installer]

        public init(id: String, distribution: String, name: String, summary: String, hasCloudImage: Bool, installers: [Installer]) {
            self.id = id
            self.distribution = distribution
            self.name = name
            self.summary = summary
            self.hasCloudImage = hasCloudImage
            self.installers = installers
        }
    }

    /// The catalog accompanies setupScripts, in the same order the chooser shows them.
    public struct ScriptCatalog: Codable, Sendable, Equatable {
        public struct Skipped: Codable, Sendable, Equatable {
            public let fileName: String
            public let reason: String

            public init(fileName: String, reason: String) {
                self.fileName = fileName
                self.reason = reason
            }
        }

        public let skipped: [Skipped]
        public let newScriptTemplate: String
        public let maximumPerMachine: Int

        public init(skipped: [Skipped], newScriptTemplate: String, maximumPerMachine: Int) {
            self.skipped = skipped
            self.newScriptTemplate = newScriptTemplate
            self.maximumPerMachine = maximumPerMachine
        }
    }

    /// Missing minimums mean this Mac can't run the selected image. Sizes are in bytes.
    public struct RestoreImage: Codable, Sendable, Equatable {
        public let os: GuestOS
        public let majorVersion: Int
        public let supportsProvisioning: Bool
        public let minimumProvisioningVersion: Int?
        public let minimumCPUCount: Int?
        public let minimumMemorySize: UInt64?
        public let isCached: Bool
        public let downloadSize: Int64?

        public init(
            os: GuestOS, majorVersion: Int, supportsProvisioning: Bool, minimumCPUCount: Int?,
            minimumMemorySize: UInt64?, isCached: Bool, downloadSize: Int64?, minimumProvisioningVersion: Int? = nil
        ) {
            self.os = os
            self.majorVersion = majorVersion
            self.supportsProvisioning = supportsProvisioning
            self.minimumProvisioningVersion = minimumProvisioningVersion
            self.minimumCPUCount = minimumCPUCount
            self.minimumMemorySize = minimumMemorySize
            self.isCached = isCached
            self.downloadSize = downloadSize
        }
    }
}
