import SwiftUI
import SwiftVMProtocol

/// The USB devices this Mac has given the app, each with a switch that hands it to this machine's guest
/// or takes it back, and the devices the machine takes by itself whenever they are there.
struct USBDevicesEditor: View {
    let machine: MachineSnapshot

    @Environment(ClientModel.self) private var client

    private var usb: HostSnapshot.USB? { client.host?.usb }

    /// Devices the machine takes by itself that aren't here right now.
    private var absentRules: [USBConfiguration.DeviceRule] {
        machine.configuration.usb.autoConnect.filter { rule in usb?.devices.contains(where: rule.matches) != true }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch usb?.availability {
            case .available:
                let devices = usb?.devices ?? []
                if devices.isEmpty {
                    note("No USB devices have been given to \(AppIdentity.current.name).")
                }
                ForEach(devices) { device in
                    row(for: device)
                }
                if machine.state != .running, !devices.isEmpty {
                    note("A device can be attached while the virtual machine is running.")
                }
            case .starting, nil:
                note("Looking for USB devices…")
            case .notSigned, .failed:
                note(USBDevicesHint.unavailable(reason: usb?.failure))
            }

            ForEach(absentRules) { rule in
                HStack(spacing: 10) {
                    Image(systemName: "cable.connector.horizontal")
                        .foregroundStyle(.secondary)
                        .frame(width: 20)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(rule.name)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("Attached whenever it is here")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Button("Stop Attaching \(rule.name) by Itself", systemImage: "minus.circle") {
                        setAutomatic(false, device: rule.id)
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Stop attaching it by itself")
                }
            }
        }
    }

    private func row(for device: USBDevice) -> some View {
        let holder = usb?.holders[String(device.id)]
        let holderName = holder.flatMap { client.machine(id: $0)?.name } ?? ""
        let isElsewhere = holder != nil && holder != machine.id
        // A guest takes a device while it runs, and can give one back for as long as it has it.
        let canChange = !isElsewhere && (machine.state == .running || holder != nil)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Image(systemName: "cable.connector.horizontal")
                    .foregroundStyle(.tint)
                    .frame(width: 20)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(device.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(isElsewhere ? "In use by “\(holderName)”" : [device.manufacturer, device.identifier].compactMap(\.self).joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 8)
                Toggle("Attach \(device.name)", isOn: attachmentBinding(for: device))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .disabled(!canChange)
                    .help(isElsewhere ? "Detach it from “\(holderName)” first" : "Hand this device to the virtual machine, or give it back to this Mac")
            }
            Toggle("Attach whenever it is plugged in", isOn: automaticBinding(for: device))
                .toggleStyle(.checkbox)
                .font(.callout)
                .padding(.leading, 30)
                .accessibilityLabel("Attach \(device.name) whenever it is plugged in")
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 4)
    }

    private func attachmentBinding(for device: USBDevice) -> Binding<Bool> {
        Binding(get: { machine.usbDevices.contains { $0.id == device.id } }, set: { attach in
            client.perform(
                .init(command: attach ? .usbAttach : .usbDetach, machine: machine.id.uuidString, usbDevice: String(device.id)),
                failure: "Couldn't \(attach ? "attach" : "detach") “\(device.name)”"
            )
        })
    }

    private func automaticBinding(for device: USBDevice) -> Binding<Bool> {
        Binding(get: { machine.configuration.usb.connectsAutomatically(device) }, set: { isOn in
            setAutomatic(isOn, device: String(device.id))
        })
    }

    private func setAutomatic(_ isOn: Bool, device: String) {
        var changes = ControlRequest.ConfigurationChanges()
        changes.usbDevice = device
        changes.connectsAutomatically = isOn
        client.perform(.init(command: .configure, machine: machine.id.uuidString, changes: changes), failure: "Couldn't save the setting")
    }
}

/// The toolbar popover for the USB devices a machine can be handed.
struct USBDevicesPopover: View {
    let machine: MachineSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("USB Devices")
                .font(.headline)

            USBDevicesEditor(machine: machine)

            USBDevicesFootnote()
        }
        .padding(16)
        .frame(width: 400)
    }
}

/// How devices get here and what attaching one means, under the list.
struct USBDevicesFootnote: View {
    var body: some View {
        Text("\(USBDevicesHint.howToGiveOne) An attached device is gone from this Mac until it is detached. Eject a drive in the guest before detaching it or pulling it out. If it is empty when you next use it, plug it in again.")
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
