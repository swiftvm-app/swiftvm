import Foundation
import Installers
import SSHIntegration
import SwiftVMProtocol
import VMCore
import VZEngine

/// Everything needed to create a Linux machine from a cloud image without running an installer.
public struct LinuxQuickCreateRequest {
    let name: String
    let distribution: LinuxDistribution
    let cpuCount: Int
    let memorySize: UInt64
    let diskCapacity: UInt64
    let userName: String
    let fullName: String
    /// Empty means key-only login.
    let password: String
    let installsSSHKey: Bool
    let selectedSSHKey: SSHKeyManager.KeyPair?
    let rosetta: Bool
    /// Let the guest run virtual machines of its own. See ``BootConfiguration/nestedVirtualization``.
    let nestedVirtualization: Bool
    /// Keep the machine's disk compressed from the start.
    let compressesDisk: Bool
    /// Draw with the Mac's GPU, on QEMU. Without Rosetta and without suspending: see
    /// ``DisplayConfiguration/acceleratesGraphics``.
    let acceleratesGraphics: Bool
    /// What to set the system up with on its first start, such as a desktop.
    let setupScripts: [SetupScript]
    /// The folder to keep the machine in. `nil` is the folder for new machines.
    let location: URL?

    public init(
        name: String, distribution: LinuxDistribution, cpuCount: Int, memorySize: UInt64, diskCapacity: UInt64,
        userName: String, fullName: String, password: String, installsSSHKey: Bool,
        selectedSSHKey: SSHKeyManager.KeyPair? = nil, rosetta: Bool, nestedVirtualization: Bool = false,
        compressesDisk: Bool = false, acceleratesGraphics: Bool = false, setupScripts: [SetupScript] = [],
        location: URL? = nil
    ) {
        self.name = name
        self.distribution = distribution
        self.cpuCount = cpuCount
        self.memorySize = memorySize
        self.diskCapacity = diskCapacity
        self.userName = userName
        self.fullName = fullName
        self.password = password
        self.installsSSHKey = installsSSHKey
        self.selectedSSHKey = selectedSSHKey
        self.rosetta = rosetta
        self.nestedVirtualization = nestedVirtualization
        self.compressesDisk = compressesDisk
        self.acceleratesGraphics = acceleratesGraphics
        self.setupScripts = setupScripts
        self.location = location
    }
}

/// Everything needed to create an empty Linux machine that boots an installer ISO.
public struct LinuxInstallerRequest {
    public enum Media {
        case localFile(URL)
        case download(LinuxDistribution, LinuxDistribution.Installer)
    }

    let name: String
    let media: Media
    let cpuCount: Int
    let memorySize: UInt64
    let diskCapacity: UInt64
    /// Let the guest run virtual machines of its own. See ``BootConfiguration/nestedVirtualization``.
    let nestedVirtualization: Bool
    /// Keep the machine's disk compressed from the start.
    let compressesDisk: Bool
    /// Draw with the Mac's GPU, on QEMU.
    let acceleratesGraphics: Bool
    /// The folder to keep the machine in. `nil` is the folder for new machines.
    let location: URL?

    public init(
        name: String, media: Media, cpuCount: Int, memorySize: UInt64, diskCapacity: UInt64,
        nestedVirtualization: Bool = false, compressesDisk: Bool = false, acceleratesGraphics: Bool = false,
        location: URL? = nil
    ) {
        self.name = name
        self.media = media
        self.cpuCount = cpuCount
        self.memorySize = memorySize
        self.diskCapacity = diskCapacity
        self.nestedVirtualization = nestedVirtualization
        self.compressesDisk = compressesDisk
        self.acceleratesGraphics = acceleratesGraphics
        self.location = location
    }
}

/// Everything needed to install macOS from a restore image.
public struct MacInstallRequest {
    let name: String
    /// The restore image to install. `nil` looks up the newest macOS this Mac can run and downloads it.
    let image: MacRestoreImage?
    let cpuCount: Int
    let memorySize: UInt64
    let diskCapacity: UInt64
    /// The account macOS creates on its first start. `nil` leaves setup to the guest's own assistant, as
    /// do images older than macOS 27.
    let account: GuestProvisioning?
    /// Add the host's SSH key to the account once the guest is up.
    let installsSSHKey: Bool
    let selectedSSHKey: SSHKeyManager.KeyPair?
    /// Have macOS let the guest tools read the desktop, for `swiftvm control`, record the screen and have
    /// Full Disk Access, so that nothing a command does stops to ask.
    let allowsReadingDesktop: Bool
    /// The folder to keep the machine in. `nil` is the folder for new machines.
    let location: URL?

    public init(
        name: String, image: MacRestoreImage?, cpuCount: Int, memorySize: UInt64, diskCapacity: UInt64,
        account: GuestProvisioning?, installsSSHKey: Bool, selectedSSHKey: SSHKeyManager.KeyPair? = nil,
        allowsReadingDesktop: Bool = true, location: URL? = nil
    ) {
        self.name = name
        self.image = image
        self.cpuCount = cpuCount
        self.memorySize = memorySize
        self.diskCapacity = diskCapacity
        self.account = account
        self.installsSSHKey = installsSSHKey
        self.selectedSSHKey = selectedSSHKey
        self.allowsReadingDesktop = allowsReadingDesktop
        self.location = location
    }

    func account(for image: MacRestoreImage) throws -> GuestProvisioning? {
        // The downloaded image can differ from the one requested. Never drop a selected key silently.
        let provisioned = image.supportsProvisioning ? account : nil
        if selectedSSHKey != nil, !installsSSHKey || provisioned?.enablesRemoteLogin != true {
            throw VMError.invalidConfiguration("An explicit SSH identity needs a macOS image that provisions an account with Remote Login.")
        }
        try provisioned?.validateForMacOS()
        return provisioned
    }
}

/// Everything needed to install Windows, from Microsoft's download or a disc of the user's, without
/// anyone sitting through its setup.
public struct WindowsInstallRequest {
    public enum Media: Equatable {
        /// Asks Microsoft for today's Windows 11 for Arm.
        case download
        /// A Windows installer disc image for Arm.
        case localFile(URL)
    }

    let name: String
    let media: Media
    let cpuCount: Int
    let memorySize: UInt64
    let diskCapacity: UInt64
    let display: DisplayConfiguration
    let userName: String
    let fullName: String
    let password: String
    /// Let this Mac's key sign in over SSH, once Windows has set SSH up.
    let installsSSHKey: Bool
    let selectedSSHKey: SSHKeyManager.KeyPair?
    /// Keep the machine's disk compressed from the start.
    let compressesDisk: Bool
    /// Draw with this Mac's GPU, through the 3D display driver. Without it, Windows has a driver for a
    /// display only, which takes any size of window as it changes.
    let acceleratesGraphics: Bool
    /// The folder to keep the machine in. `nil` is the folder for new machines.
    let location: URL?

    public init(
        name: String, media: Media, cpuCount: Int, memorySize: UInt64, diskCapacity: UInt64,
        display: DisplayConfiguration, userName: String, fullName: String, password: String, installsSSHKey: Bool,
        selectedSSHKey: SSHKeyManager.KeyPair? = nil, compressesDisk: Bool = false,
        acceleratesGraphics: Bool = false, location: URL? = nil
    ) {
        self.name = name
        self.media = media
        self.cpuCount = cpuCount
        self.memorySize = memorySize
        self.diskCapacity = diskCapacity
        self.display = display
        self.userName = userName
        self.fullName = fullName
        self.password = password
        self.installsSSHKey = installsSSHKey
        self.selectedSSHKey = selectedSSHKey
        self.compressesDisk = compressesDisk
        self.acceleratesGraphics = acceleratesGraphics
        self.location = location
    }
}

/// Everything needed to make a machine from a template.
public struct TemplateCreateRequest {
    let name: String
    let template: VMTemplate
    /// `nil` is as many processors as the template has.
    let cpuCount: Int?
    /// `nil` is as much memory as the template has.
    let memorySize: UInt64?
    /// The size to grow the disk to. `nil` leaves it as large as the template's.
    let diskCapacity: UInt64?
    /// The folder to keep the machine in. `nil` is the folder for new machines.
    let location: URL?

    public init(
        name: String, template: VMTemplate, cpuCount: Int? = nil, memorySize: UInt64? = nil,
        diskCapacity: UInt64? = nil, location: URL? = nil
    ) {
        self.name = name
        self.template = template
        self.cpuCount = cpuCount
        self.memorySize = memorySize
        self.diskCapacity = diskCapacity
        self.location = location
    }
}
