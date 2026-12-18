import Foundation
import SwiftVMProtocol
import VMCore
import VMNetworking

extension MachineHost {
    /// Forwards a port on this Mac to a port in `machine`. Takes effect at once if the machine is running.
    public func addPortForward(_ forward: PortForward, to machine: VirtualMachine) throws {
        guard forward.hostPort > 0, forward.guestPort > 0 else {
            throw VMError.invalidConfiguration("Ports are numbers from 1 to 65535.")
        }
        guard !machine.configuration.networkInterfaces.isEmpty else {
            throw VMError.invalidConfiguration("“\(machine.name)” has no network interface.")
        }
        for other in library.machines {
            let taken = other.configuration.networkInterfaces.flatMap(\.portForwards)
                .contains { $0.hostPort == forward.hostPort && $0.transport == forward.transport }
            if taken {
                let owner = other.id == machine.id ? "this virtual machine" : "“\(other.name)”"
                throw VMError.invalidConfiguration(
                    "\(forward.transport.rawValue.uppercased()) port \(forward.hostPort) on this Mac already leads to \(owner)."
                )
            }
        }
        try machine.updateConfiguration { $0.networkInterfaces[0].portForwards.append(forward) }
    }

    public func removePortForward(_ id: UUID, from machine: VirtualMachine) throws {
        try machine.updateConfiguration { configuration in
            for index in configuration.networkInterfaces.indices {
                configuration.networkInterfaces[index].portForwards.removeAll { $0.id == id }
            }
        }
    }

    /// Opens the forwarded ports of machines that are running and closes those of machines that aren't.
    /// Called whenever something they depend on may have changed, and regularly to retry ports that
    /// couldn't be opened.
    func syncPortForwards() {
        var routes: [UUID: PortRelay.Route] = [:]
        for machine in library.machines where machine.state == .running || machine.state == .paused {
            guard let address = address(for: machine).flatMap(IPv4Address.init) else { continue }
            for forward in machine.configuration.networkInterfaces.flatMap(\.portForwards) {
                routes[forward.id] = PortRelay.Route(
                    transport: forward.transport, hostPort: forward.hostPort,
                    guestAddress: address, guestPort: forward.guestPort,
                    allowsOtherDevices: forward.allowsOtherDevices
                )
            }
        }
        portForwarder.apply(routes)
    }
}
