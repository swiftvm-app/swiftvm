import Foundation
import Installers
import QEMUEngine
import SwiftVMProtocol
import Virtualization
import VMCore
import VMNetworking

extension MachineHost {
    public func hostSnapshot() -> HostSnapshot {
        let subnet = networkManager?.defaultSubnet
        let backend: HostSnapshot.WindowsGraphics.DirectXBackend? = switch qemuProvider?.directXBackend(on: windowsGraphics.host) {
        case .dxmt: .dxmt
        case .d3dMetal: .d3dMetal
        case nil: nil
        }
        var runnerSnapshot = runners.snapshot
        runnerSnapshot.images = runnerImages.shown
        return HostSnapshot(
            settings: .init(
                downloadsDirectory: downloader.cacheDirectory, deletesMachinesPermanently: settings.deletesMachinesPermanently,
                prefersDXMT: settings.prefersDXMT
            ),
            machinesDirectory: library.machinesDirectory, defaultMachinesDirectory: library.defaultMachinesDirectory,
            templatesDirectory: templates.directory, defaultTemplatesDirectory: templates.defaultDirectory,
            isTemplatesDirectoryMissing: templates.isDirectoryMissing,
            defaultDownloadsDirectory: ImageDownloader.defaultCacheDirectory,
            isUsingDefaultDownloadsDirectory: isUsingDefaultDownloadsDirectory, isSSHIncludeInstalled: isSSHIncludeInstalled,
            subnet: subnet?.description, hostAddress: subnet?.hostAddress.description, usb: usbSnapshot(),
            qemu: .init(
                isAvailable: qemuProvider?.isAvailable == true, canAccelerateGraphics: qemuProvider?.canAccelerateGraphics == true,
                canAccelerateWindowsGraphics: qemuProvider?.canAccelerateWindowsGraphics == true,
                canUseD3DMetal: qemuProvider?.canUseD3DMetal == true
            ),
            windowsGraphics: .init(
                d3dMetal: windowsGraphics.d3dMetal, d3dMetalVersion: windowsGraphics.d3dMetalVersion,
                hasRosetta: windowsGraphics.hasRosetta, directXBackend: backend
            ),
            isBridgingEntitled: BridgedNetworking.isEntitled,
            bridgedInterfaces: BridgedNetworking.interfaces.map { .init(identifier: $0.id, name: $0.name) },
            isNestedVirtualizationSupported: VZGenericPlatformConfiguration.isNestedVirtualizationSupported,
            isLinuxRosettaInstalled: VZLinuxRosettaDirectoryShare.availability == .installed,
            cpuCount: HostResources.cpuCount, maximumGuestMemorySize: HostResources.maximumGuestMemorySize,
            maximumDiskGigabytes: HostResources.maximumDiskGigabytes,
            recommendations: GuestFamily.allCases.map { family in
                .init(
                    family: family, cpuCount: HostResources.recommendedCPUCount(for: family),
                    memorySize: HostResources.recommendedMemorySize(for: family),
                    diskCapacity: HostResources.recommendedDiskCapacity(for: family),
                    userName: Self.suggestedUserName(for: family, from: NSUserName())
                )
            },
            generalError: generalError, templateProblem: templateProblem, unavailableMachines: library.unavailableMachines,
            templates: templates.templates.map { template in
                var copy = template
                copy.configuration = template.configuration.forClient
                return .init(template: copy, url: templateURL(for: template), diskGrowthNote: GuestIntegration.diskGrowthNote(for: copy.configuration))
            },
            runners: runnerSnapshot
        )
    }

    private func usbSnapshot() -> HostSnapshot.USB {
        let availability: HostSnapshot.USB.Availability
        var failure: String?
        switch usb.availability {
        case .starting: availability = .starting
        case .available: availability = .available
        case .notSigned: availability = .notSigned
        case .failed(let reason):
            availability = .failed
            failure = reason
        }
        var holders: [String: UUID] = [:]
        for device in usb.devices {
            holders[String(device.id)] = usb.holder(of: device.id)?.id
        }
        var rules: [String: [USBConfiguration.DeviceRule]] = [:]
        for machine in library.machines where !machine.configuration.usb.autoConnect.isEmpty {
            rules[machine.id.uuidString] = machine.configuration.usb.autoConnect
        }
        return HostSnapshot.USB(availability: availability, failure: failure, devices: usb.devices, holders: holders, rules: rules)
    }
}
