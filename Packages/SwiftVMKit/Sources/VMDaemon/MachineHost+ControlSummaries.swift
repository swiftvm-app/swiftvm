import GuestChannel
import SwiftVMProtocol
import VMCore
import VMNetworking

extension MachineHost {
    func summary(of creation: MachineCreation) -> CreationSummary {
        CreationSummary(
            name: creation.name, system: creation.os.summary,
            status: creation.status, fraction: creation.fraction, error: creation.errorMessage
        )
    }

    func templatesResponse() -> ControlResponse {
        ControlResponse(ok: true, note: missingTemplatesFolderNote, templates: templates.templates.map { template in
            TemplateSummary(
                id: template.id, name: template.name, createdAt: template.createdAt, system: template.configuration.os.summary,
                cpuCount: template.configuration.cpuCount, memorySize: template.configuration.memorySize,
                diskAllocated: templates.allocatedSize(of: template), diskCapacity: template.configuration.totalDiskCapacity
            )
        })
    }

    func summary(of device: USBDevice) -> USBDeviceSummary {
        USBDeviceSummary(
            id: device.id, name: device.name, identifier: device.identifier, manufacturer: device.manufacturer,
            serialNumber: device.serialNumber, machine: usb.holder(of: device.id)?.name
        )
    }

    func snapshots(of machine: VirtualMachine) -> ControlResponse {
        ControlResponse(ok: true, machines: [summary(of: machine)], snapshots: machine.snapshots.map { snapshot in
            SnapshotSummary(id: snapshot.id, name: snapshot.name, createdAt: snapshot.createdAt, includesMemory: snapshot.includesMemory)
        })
    }

    func details(_ machine: VirtualMachine) -> ControlResponse {
        let configuration = machine.configuration
        var summary = summary(of: machine)
        summary.details = MachineDetails(
            location: machine.bundle.url.path,
            macAddress: configuration.networkInterfaces.first?.macAddress,
            drives: configuration.removableImages.map { .init(path: $0.path, readOnly: $0.readOnly) },
            sharedFolders: configuration.sharedFolders.map { .init(name: $0.name, path: $0.path, readOnly: $0.readOnly) },
            forwards: configuration.networkInterfaces.flatMap(\.portForwards).map { forward in
                let status: String? = switch portForwarder.statuses[forward.id] {
                case .listening: "listening"
                case .starting: "starting"
                case .failed(let reason): reason
                case nil: nil
                }
                return .init(
                    hostPort: forward.hostPort, guestPort: forward.guestPort, udp: forward.transport == .udp,
                    allowsOtherDevices: forward.allowsOtherDevices, status: status
                )
            },
            snapshotCount: machine.snapshots.count,
            guestTools: MachineDetails.GuestTools(version: machine.agent.version, kernel: machine.agent.kernel),
            sharesClipboard: configuration.clipboard.isShared,
            usbDevices: machine.usbDevices.map { self.summary(of: $0) },
            usbAutoConnect: configuration.usb.autoConnect.map { "\($0.name) (\($0.id))" },
            // The step a script ended at says nothing once it has come to its end.
            setup: machine.agent.setup.map { .init(name: $0.name, state: $0.state.rawValue, step: $0.state == .finished ? nil : $0.step) },
            // Of what the agent says it does, the kinds of job this app knows: no other word of a
            // guest's is passed on.
            automation: MachineDetails.Automation(
                isAllowed: configuration.automation.isAllowed,
                features: GuestFeature.jobs.filter(machine.agent.offers)
            ),
            locked: machine.agent.offers(GuestFeature.lock) ? machine.agent.isLocked : nil,
            networkMode: configuration.networkInterfaces.first.map { $0.usesSharedNetwork ? "shared" : "bridged" },
            bridgedInterfaceIdentifier: configuration.networkInterfaces.first?.bridgedInterfaceIdentifier
        )
        return ControlResponse(ok: true, machines: [summary])
    }

    func summary(of machine: VirtualMachine) -> MachineSummary {
        machine.refreshDiskUsage()
        let configuration = machine.configuration
        return MachineSummary(
            id: machine.id,
            name: machine.name,
            state: machine.state.rawValue,
            system: configuration.os.summary,
            family: configuration.os.family.rawValue,
            address: address(for: machine),
            sshAlias: configuration.ssh.alias.isEmpty ? nil : configuration.ssh.alias,
            cpuCount: configuration.cpuCount,
            memorySize: configuration.memorySize,
            diskAllocated: machine.allocatedDiskSize,
            diskCapacity: configuration.totalDiskCapacity,
            usage: machine.usage.map { MachineUsage(cpuPercent: $0.cpuPercent, memoryBytes: $0.memoryBytes) }
        )
    }

    func success(_ machine: VirtualMachine) -> ControlResponse {
        ControlResponse(ok: true, machines: [summary(of: machine)])
    }
}
