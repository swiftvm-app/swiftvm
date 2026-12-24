import Foundation

/// State shared by the library, the settings window and the creation forms.
public struct HostSnapshot: Codable, Sendable, Equatable {
    public let settings: Settings
    public let machinesDirectory: URL
    public let defaultMachinesDirectory: URL
    public let templatesDirectory: URL
    public let defaultTemplatesDirectory: URL
    public let isTemplatesDirectoryMissing: Bool
    public let defaultDownloadsDirectory: URL
    public let isUsingDefaultDownloadsDirectory: Bool
    public let isSSHIncludeInstalled: Bool
    public let subnet: String?
    public let hostAddress: String?
    public let usb: USB
    public let qemu: QEMU
    public let windowsGraphics: WindowsGraphics
    public let isBridgingEntitled: Bool
    public let bridgedInterfaces: [ControlResponse.NetworkInterface]
    public let isNestedVirtualizationSupported: Bool
    public let isLinuxRosettaInstalled: Bool
    public let cpuCount: Int
    public let maximumGuestMemorySize: UInt64
    public let maximumDiskGigabytes: Int
    public let recommendations: [Recommendation]
    public let generalError: VMErrorInfo?
    public let templateProblem: VMErrorInfo?
    public let unavailableMachines: [UnavailableMachine]
    public let templates: [Template]
    /// The repositories that are served in the background. `nil` from a daemon older than this.
    public let runners: RunnerSnapshot?

    private enum CodingKeys: String, CodingKey {
        case settings, machinesDirectory, defaultMachinesDirectory, templatesDirectory, defaultTemplatesDirectory
        case isTemplatesDirectoryMissing, defaultDownloadsDirectory, isUsingDefaultDownloadsDirectory
        case isSSHIncludeInstalled, subnet, hostAddress, usb, qemu, windowsGraphics, isBridgingEntitled, bridgedInterfaces
        case isNestedVirtualizationSupported, isLinuxRosettaInstalled, cpuCount, maximumGuestMemorySize, maximumDiskGigabytes
        case recommendations, generalError, templateProblem, unavailableMachines, templates, runners
    }

    public init(
        settings: Settings, machinesDirectory: URL, defaultMachinesDirectory: URL,
        templatesDirectory: URL, defaultTemplatesDirectory: URL, isTemplatesDirectoryMissing: Bool,
        defaultDownloadsDirectory: URL, isUsingDefaultDownloadsDirectory: Bool, isSSHIncludeInstalled: Bool,
        subnet: String?, hostAddress: String?, usb: USB, qemu: QEMU, windowsGraphics: WindowsGraphics,
        isBridgingEntitled: Bool, bridgedInterfaces: [ControlResponse.NetworkInterface],
        isNestedVirtualizationSupported: Bool, isLinuxRosettaInstalled: Bool,
        cpuCount: Int, maximumGuestMemorySize: UInt64, maximumDiskGigabytes: Int, recommendations: [Recommendation],
        generalError: VMErrorInfo?, templateProblem: VMErrorInfo?, unavailableMachines: [UnavailableMachine], templates: [Template],
        runners: RunnerSnapshot? = nil
    ) {
        self.settings = settings
        self.machinesDirectory = machinesDirectory
        self.defaultMachinesDirectory = defaultMachinesDirectory
        self.templatesDirectory = templatesDirectory
        self.defaultTemplatesDirectory = defaultTemplatesDirectory
        self.isTemplatesDirectoryMissing = isTemplatesDirectoryMissing
        self.defaultDownloadsDirectory = defaultDownloadsDirectory
        self.isUsingDefaultDownloadsDirectory = isUsingDefaultDownloadsDirectory
        self.isSSHIncludeInstalled = isSSHIncludeInstalled
        self.subnet = subnet
        self.hostAddress = hostAddress
        self.usb = usb
        self.qemu = qemu
        self.windowsGraphics = windowsGraphics
        self.isBridgingEntitled = isBridgingEntitled
        self.bridgedInterfaces = bridgedInterfaces
        self.isNestedVirtualizationSupported = isNestedVirtualizationSupported
        self.isLinuxRosettaInstalled = isLinuxRosettaInstalled
        self.cpuCount = cpuCount
        self.maximumGuestMemorySize = maximumGuestMemorySize
        self.maximumDiskGigabytes = maximumDiskGigabytes
        self.recommendations = recommendations
        self.generalError = generalError
        self.templateProblem = templateProblem
        self.unavailableMachines = unavailableMachines
        self.templates = templates
        self.runners = runners
    }

    public struct Settings: Codable, Sendable, Equatable {
        public let downloadsDirectory: URL
        public let deletesMachinesPermanently: Bool
        public let prefersDXMT: Bool

        private enum CodingKeys: String, CodingKey {
            case downloadsDirectory, deletesMachinesPermanently, prefersDXMT
        }

        public init(downloadsDirectory: URL, deletesMachinesPermanently: Bool, prefersDXMT: Bool) {
            self.downloadsDirectory = downloadsDirectory
            self.deletesMachinesPermanently = deletesMachinesPermanently
            self.prefersDXMT = prefersDXMT
        }
    }

    public struct USB: Codable, Sendable, Equatable {
        public enum Availability: String, Codable, Sendable {
            case starting, available, notSigned, failed
        }

        public let availability: Availability
        public let failure: String?
        public let devices: [USBDevice]
        /// The machine holding each device, keyed by the device's decimal ID.
        public let holders: [String: UUID]
        /// Auto-connect rules by machine UUID, including rules for absent devices.
        public let rules: [String: [USBConfiguration.DeviceRule]]

        private enum CodingKeys: String, CodingKey {
            case availability, failure, devices, holders, rules
        }

        public init(
            availability: Availability, failure: String?, devices: [USBDevice],
            holders: [String: UUID], rules: [String: [USBConfiguration.DeviceRule]]
        ) {
            self.availability = availability
            self.failure = failure
            self.devices = devices
            self.holders = holders
            self.rules = rules
        }
    }

    public struct QEMU: Codable, Sendable, Equatable {
        public let isAvailable: Bool
        public let canAccelerateGraphics: Bool
        public let canAccelerateWindowsGraphics: Bool
        public let canUseD3DMetal: Bool

        private enum CodingKeys: String, CodingKey {
            case isAvailable, canAccelerateGraphics, canAccelerateWindowsGraphics, canUseD3DMetal
        }

        public init(isAvailable: Bool, canAccelerateGraphics: Bool, canAccelerateWindowsGraphics: Bool, canUseD3DMetal: Bool) {
            self.isAvailable = isAvailable
            self.canAccelerateGraphics = canAccelerateGraphics
            self.canAccelerateWindowsGraphics = canAccelerateWindowsGraphics
            self.canUseD3DMetal = canUseD3DMetal
        }
    }

    public struct WindowsGraphics: Codable, Sendable, Equatable {
        public enum DirectXBackend: String, Codable, Sendable {
            case dxmt, d3dMetal
        }

        public let d3dMetal: URL?
        public let d3dMetalVersion: String?
        public let hasRosetta: Bool
        public let directXBackend: DirectXBackend?

        private enum CodingKeys: String, CodingKey {
            case d3dMetal, d3dMetalVersion, hasRosetta, directXBackend
        }

        public init(d3dMetal: URL?, d3dMetalVersion: String?, hasRosetta: Bool, directXBackend: DirectXBackend?) {
            self.d3dMetal = d3dMetal
            self.d3dMetalVersion = d3dMetalVersion
            self.hasRosetta = hasRosetta
            self.directXBackend = directXBackend
        }
    }

    public struct Recommendation: Codable, Sendable, Equatable {
        public let family: GuestFamily
        public let cpuCount: Int
        public let memorySize: UInt64
        public let diskCapacity: UInt64
        public let userName: String?

        private enum CodingKeys: String, CodingKey {
            case family, cpuCount, memorySize, diskCapacity, userName
        }

        public init(family: GuestFamily, cpuCount: Int, memorySize: UInt64, diskCapacity: UInt64, userName: String? = nil) {
            self.family = family
            self.cpuCount = cpuCount
            self.memorySize = memorySize
            self.diskCapacity = diskCapacity
            self.userName = userName
        }
    }

    /// The package can have a different name from the template the user sees.
    public struct Template: Codable, Sendable, Equatable, Identifiable {
        public let template: VMTemplate
        public let url: URL?
        public let diskGrowthNote: String
        public var id: UUID { template.id }

        private enum CodingKeys: String, CodingKey {
            case template, url, diskGrowthNote
        }

        public init(template: VMTemplate, url: URL?, diskGrowthNote: String) {
            self.template = template
            self.url = url
            self.diskGrowthNote = diskGrowthNote
        }
    }
}
