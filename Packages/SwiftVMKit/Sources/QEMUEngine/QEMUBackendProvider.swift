import Foundation
import SwiftVMProtocol
import VMCore
import VMNetworking

/// Starts the machines that run on QEMU, on the same network as every other machine.
@MainActor
public final class QEMUBackendProvider: VMBackendProvider {
    private let networkManager: NetworkManager
    /// The QEMU inside the app. `nil` in a copy of the app that was built without it.
    private let installation: QEMUInstallation?
    /// What on this Mac decides where Windows' Direct3D is drawn, as it is when a machine starts.
    public var directXHost: @MainActor () -> DirectXHost
    /// Has this Mac reset a USB device that a guest had.
    private let resetUSBDevice: @MainActor (USBDevice.ID) async -> Void

    public init(
        networkManager: NetworkManager, installation: QEMUInstallation?,
        directXHost: @escaping @MainActor () -> DirectXHost = { DirectXHost() },
        resetUSBDevice: @escaping @MainActor (USBDevice.ID) async -> Void = { _ in }
    ) {
        self.networkManager = networkManager
        self.installation = installation
        self.directXHost = directXHost
        self.resetUSBDevice = resetUSBDevice
    }

    /// Whether this copy of the app can run machines on QEMU.
    public var isAvailable: Bool { installation != nil }

    /// Whether this copy of the app's QEMU lets a guest draw with the Mac's GPU.
    public var canAccelerateGraphics: Bool { installation?.acceleratesGraphics ?? false }
    /// Whether it lets a Windows guest do so, which takes Direct3D besides.
    public var canAccelerateWindowsGraphics: Bool { canAccelerateGraphics && installation?.supportsDirect3D == true }
    /// Whether it can run Windows' Direct3D on D3DMetal, once that and Rosetta are installed.
    public var canUseD3DMetal: Bool { canAccelerateWindowsGraphics && installation?.supportsD3DMetal == true }

    /// What a Windows guest would draw its Direct3D with on `host`, or `nil` if it can't use the Mac's
    /// GPU at all.
    public func directXBackend(on host: DirectXHost) -> DirectXBackend? {
        guard canAccelerateWindowsGraphics, let installation else { return nil }
        return installation.directXBackend(on: host)
    }

    public func makeBackend(for machine: VirtualMachine, console: SerialConsole.GuestEnd, ownership: PackageOwnership) async throws -> any VMBackend {
        guard machine.configuration.engine == .qemu else { throw VMError.unsupportedEngine(machine.configuration.engine) }
        guard let installation else { throw QEMUError.notInstalled }

        // Memory that was saved expects the display it was saved with. A guest that starts afresh
        // gets the one that follows the window once it has the driver for it.
        let isRestoring = machine.state == .restoring
        let current = machine.configuration
        let adapter: DisplayAdapter = if isRestoring {
            current.display.adapter ?? .framebuffer
        } else if current.os.family == .linux {
            // Linux brings the driver for a virtio GPU along, whether it draws with the Mac's GPU or not.
            current.display.acceleratesGraphics ? .virtioGPU3D : .virtioGPU
        } else {
            Self.windowsDisplayAdapter(for: current.installation, installation: installation)
        }
        if adapter == .virtioGPU3D {
            guard !isRestoring else {
                throw QEMUError.didNotStart("A machine with graphics acceleration can't resume saved memory.")
            }
            guard installation.acceleratesGraphics else {
                throw QEMUError.didNotStart("This copy of SwiftVM's QEMU was built without graphics acceleration.")
            }
            // Custom builds can leave out Direct3D, which Windows' 3D driver needs.
            guard current.os.family != .windows || installation.supportsDirect3D else {
                throw QEMUError.didNotStart("This copy of SwiftVM's QEMU was built without Direct3D, which Windows' 3D driver needs.")
            }
        }
        if machine.configuration.display.adapter != adapter {
            try machine.updateConfiguration { $0.display.adapter = adapter }
        }

        let configuration = machine.configuration
        // Linux draws OpenGL, which needs neither backend.
        let directX = adapter == .virtioGPU3D && configuration.os.family == .windows
            ? installation.directXBackend(on: directXHost()) : .dxmt
        let network = configuration.networkInterfaces.contains(where: \.usesSharedNetwork)
            ? try await networkManager.acquireDefaultNetwork(for: machine.id) : nil
        do {
            return try QEMUBackend(
                configuration: configuration, bundle: machine.bundle, ownership: ownership, installation: installation, adapter: adapter,
                directX: directX, network: network, console: console,
                pressesKeyToBootInstaller: Self.bootsInstaller(configuration, bundle: machine.bundle),
                resetUSBDevice: resetUSBDevice
            )
        } catch {
            networkManager.release(user: machine.id)
            throw error
        }
    }

    public func backendDidStop(for machine: VirtualMachine) {
        networkManager.release(user: machine.id)
    }

    static func windowsDisplayAdapter(for configuration: InstallationConfiguration, installation: QEMUInstallation) -> DisplayAdapter {
        if configuration.hasAcceleratedDisplayDriver {
            // The 3D installer removes the display-only driver. Without Direct3D in this copy of the
            // app, the firmware's framebuffer still works; a plain virtio GPU may have no driver.
            return installation.acceleratesGraphics && installation.supportsDirect3D ? .virtioGPU3D : .framebuffer
        }
        return configuration.hasDisplayDriver ? .virtioGPU : .framebuffer
    }

    /// Whether the machine is about to start an installer disc: one is plugged in, and nothing has
    /// been written to the disk it would install to. Once the installer has written there, a start goes
    /// to what it wrote, which is where the installation carries on.
    static func bootsInstaller(_ configuration: VMConfiguration, bundle: VMBundle) -> Bool {
        // Only Windows' disc waits for a key. On a Linux disc, a key stops the boot menu's countdown.
        guard configuration.os.family == .windows, let disk = configuration.systemDisk,
              configuration.removableImages.contains(where: { RemovableImage.isDiscImage($0.url) })
        else { return false }
        return bundle.allocatedSize(of: [disk]) < 16 << 20
    }
}
