import Foundation
import Installers
import SwiftVMProtocol
import VMCore
import VMNetworking

extension MachineHost {
    /// The address reserved for every machine, applied when the default network is created.
    func networkPlan() -> NetworkPlan {
        NetworkPlan(interfaces: library.machines.flatMap { reservedInterfaces(of: $0) })
    }

    public func setNetwork(of machine: VirtualMachine, bridgedTo identifier: String?) throws {
        var edited = machine.configuration
        try selectNetwork(of: machine, bridgedTo: identifier, in: &edited)
        try saveConfiguration(edited, for: machine)
    }

    func selectNetwork(of machine: VirtualMachine, bridgedTo identifier: String?, in edited: inout VMConfiguration) throws {
        guard machine.state == .stopped, machine.activity == nil else {
            throw VMError.invalidConfiguration("Shut down the virtual machine before changing its network.")
        }
        guard let interface = machine.configuration.networkInterfaces.first else {
            throw VMError.invalidConfiguration("“\(machine.name)” has no network interface.")
        }
        if let identifier { _ = try BridgedNetworking.interface(named: identifier) }
        guard interface.bridgedInterfaceIdentifier != identifier else { return }
        edited.networkInterfaces[0].bridgedInterfaceIdentifier = identifier
        edited.networkInterfaces[0].ipv4Address = identifier == nil ? allocateAddress()?.description : nil
    }

    /// Changes the network card's address for the next boot, keeping a cloud image's setup disc in step.
    public func setMACAddress(_ value: String, for machine: VirtualMachine) throws {
        var edited = machine.configuration
        try selectMACAddress(value, for: machine, in: &edited)
        try saveConfiguration(edited, for: machine)
    }

    func selectMACAddress(_ value: String, for machine: VirtualMachine, in edited: inout VMConfiguration) throws {
        guard machine.state == .stopped, machine.activity == nil else {
            throw VMError.invalidConfiguration("Shut down the virtual machine and wait for its current work to finish before changing its MAC address.")
        }
        guard let interface = machine.configuration.networkInterfaces.first else {
            throw VMError.invalidConfiguration("“\(machine.name)” has no network interface.")
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let address = MACAddress(trimmed), address.description == trimmed.lowercased() else {
            throw VMError.invalidConfiguration("Enter six pairs of hexadecimal digits separated by colons, such as 02:1a:2b:3c:4d:5e.")
        }
        guard address.octets[0] & 1 == 0, address.octets.contains(where: { $0 != 0 }) else {
            throw VMError.invalidConfiguration("Use a nonzero unicast MAC address, not a multicast or broadcast address.")
        }
        guard MACAddress(interface.macAddress) != address else { return }
        for other in library.machines {
            let taken = other.configuration.networkInterfaces.enumerated().contains { index, interface in
                !(other.id == machine.id && index == 0) && MACAddress(interface.macAddress) == address
            }
            if taken {
                throw VMError.invalidConfiguration("That MAC address is already used by “\(other.name)”.")
            }
        }
        edited.networkInterfaces[0].macAddress = address.description
    }

    /// Validate every field before changing either the configuration or its setup disc. One edit
    /// can change the card, its attachment and other settings together.
    func saveConfiguration(_ edited: VMConfiguration, for machine: VirtualMachine) throws {
        let previous = machine.configuration
        if let address = edited.networkInterfaces.first?.macAddress, address != previous.networkInterfaces.first?.macAddress {
            try machine.withPackageOwnership {
                let seedURL = machine.bundle.seedImageURL
                let seed = previous.os.family == .linux && previous.installation.attachesSeedImage
                    && FileManager.default.fileExists(atPath: seedURL.path) ? try Data(contentsOf: seedURL) : nil
                do {
                    if seed != nil {
                        try CloudInitSeed.updateNetwork(at: seedURL, macAddress: address)
                    }
                    try machine.updateConfiguration { $0 = edited }
                } catch {
                    // A failed settings write must not leave the setup disc looking for another network card.
                    if let seed { try seed.write(to: seedURL, options: .atomic) }
                    throw error
                }
            }
        } else {
            try machine.updateConfiguration { $0 = edited }
        }
        guard previous.networkInterfaces != edited.networkInterfaces else { return }
        observedAddresses[machine.id] = nil
        lastSeenAddresses[machine.id] = nil
        syncSSHConfiguration()
        syncPortForwards()
    }

    /// Moves every machine's reserved address along when the default network changes subnet.
    func remapReservedAddresses(from previous: IPv4Subnet) {
        for machine in library.machines {
            do {
                try updateReservation(of: machine, movingFrom: previous)
            } catch {
                machine.lastError = VMErrorInfo(title: "Couldn't update the address of “\(machine.name)”", message: error.localizedDescription)
            }
        }
        syncSSHConfiguration()
    }

    func updateReservation(of machine: VirtualMachine, movingFrom previous: IPv4Subnet? = nil) throws {
        let interfaces = reservedInterfaces(of: machine, movingFrom: previous)
        try machine.updateConfiguration { $0.networkInterfaces = interfaces }
    }

    /// The network takes all its reservations when it starts, including those not yet saved to disk.
    private func reservedInterfaces(of machine: VirtualMachine, movingFrom previous: IPv4Subnet? = nil) -> [NetworkInterfaceConfiguration] {
        var interfaces = machine.configuration.networkInterfaces
        guard let networkManager else { return interfaces }
        for index in interfaces.indices {
            guard interfaces[index].usesSharedNetwork, let address = interfaces[index].ipv4Address.flatMap(IPv4Address.init),
                  !networkManager.defaultSubnet.contains(address) else { continue }
            interfaces[index].ipv4Address = networkManager.reservation(for: address, movingFrom: previous).description
        }
        return interfaces
    }

    /// An unused address on the default network for a new machine.
    public func allocateAddress() -> IPv4Address? {
        guard let networkManager else { return nil }
        let used = Set(library.machines.flatMap { machine in
            reservedInterfaces(of: machine).filter(\.usesSharedNetwork).compactMap { $0.ipv4Address.flatMap(IPv4Address.init) }
        })
        // A machine whose disk isn't connected comes back with the address it had.
        let away = library.unavailableMachines.flatMap { $0.ipv4Addresses.compactMap(IPv4Address.init) }
        return networkManager.defaultSubnet.firstAvailableAddress(excluding: used.union(away))
    }
}
