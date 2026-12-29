import Foundation
import Installers
import Observation
import SwiftVMProtocol
import VMCore
import VMNetworking

extension MachineHost {
    /// How many reservations the default network has to spare for machines added while it is up. The rest
    /// of its addresses are left to guests that don't identify themselves by MAC address, which no
    /// reservation applies to.
    private static let spareReservations = 64
    /// How many addresses that were never leased the spare ones leave, while there are that many.
    private static let addressesLeftUnused = 32

    /// The address reserved for every machine, applied when the default network is created, and some to
    /// spare for the machines added before it is created again.
    func networkPlan() -> NetworkPlan {
        var plan = NetworkPlan(interfaces: library.machines.flatMap { reservedInterfaces(of: $0) })
        guard let networkManager else { return plan }
        // An address that was leased before goes to the same guest again. The spare ones are therefore some
        // that never were, as long as enough of those are left for guests without a reservation.
        let leased = Set(DHCPLeases.leases(in: leasesURL).map(\.address))
        let available = networkManager.defaultSubnet.availableAddressesFromLast(excluding: addressesInUse())
        let spare = available.filter { !leased.contains($0) }.dropLast(Self.addressesLeftUnused) + available.filter(leased.contains)
        plan.reservations += spare.prefix(Self.spareReservations).map { .init(macAddress: .random(), address: $0) }
        return plan
    }

    /// Takes a reservation of the live network that no machine has. `nil` when the network isn't up, or
    /// has none left.
    func takeReservation() -> NetworkPlan.Reservation? {
        guard let networkManager, let network = networkManager.liveDefaultNetwork else { return nil }
        // A guest without a reservation can hold an address that is reserved.
        let addresses = addressesInUse().union(addressesHeldByRunningMachines(on: network))
        return networkManager.takeReservation(excluding: macAddressesInUse(), addresses)
    }

    /// Gives a machine that came back, or was brought from elsewhere, a network identity of its own if
    /// another machine has its MAC address or its IP address by now. A reservation is for one machine only.
    ///
    /// A guest that is suspended keeps the card it was saved with, so its turn comes once it has shut down.
    ///
    /// - Parameter keepingMACAddress: Leave a machine alone that shares its MAC address. Its guest may be set
    ///   up for that one, and works as long as the other machine doesn't run, which `checkCard` sees to.
    func settleNetwork(of machine: VirtualMachine, keepingMACAddress: Bool = false) {
        guard library.machine(id: machine.id) === machine,
              let interface = reservedInterfaces(of: machine).first else { return }
        let clash = "“\(machine.name)” has the network address of another virtual machine"
        // Said again below while it is so.
        if machine.notice?.title == clash { machine.notice = nil }
        // One that has yet to give up what it shares doesn't take it from the machine it shares it with.
        let others = library.machines.filter { $0 !== machine }
        let cardOwners = others.filter { machinesToSettle[$0.id]?.macAddress != true }
        let addressOwners = others.filter { machinesToSettle[$0.id]?.address != true }
        let sharesMACAddress = MACAddress(interface.macAddress).map(macAddressesInUse(by: cardOwners).contains) == true
        let sharesAddress = interface.usesSharedNetwork
            && interface.ipv4Address.flatMap(IPv4Address.init).map(addressesInUse(by: addressOwners).contains) == true
        guard sharesMACAddress ? !keepingMACAddress : sharesAddress else { return }
        guard machine.state == .stopped, machine.activity == nil else {
            if machine.state == .suspended {
                machine.notice = VMErrorInfo(
                    title: clash,
                    message: "It can't be resumed while the other one runs. “\(machine.name)” gets an address of its own when it has been shut down."
                )
            }
            settleNetworkOnceStopped(machine, sharing: (sharesMACAddress, sharesAddress))
            return
        }

        var edited = machine.configuration
        edited.networkInterfaces[0] = interface
        if sharesMACAddress, interface.usesSharedNetwork, let reservation = takeReservation() {
            edited.networkInterfaces[0].macAddress = reservation.macAddress.description
            edited.networkInterfaces[0].ipv4Address = reservation.address.description
        } else {
            // With a MAC address that is its own the guest keeps finding its card, so that one stays.
            if sharesMACAddress { edited.networkInterfaces[0].macAddress = MACAddress.random().description }
            if sharesAddress { edited.networkInterfaces[0].ipv4Address = allocateAddress()?.description }
        }
        do {
            try saveConfiguration(edited, for: machine)
        } catch {
            machine.lastError = VMErrorInfo(title: "Couldn't update the address of “\(machine.name)”", message: error.localizedDescription)
            return
        }
        // macOS and Windows take any card. A Linux guest that was set up from a cloud image looks for the
        // one it had, and nothing on the Mac's side can tell it otherwise.
        if sharesMACAddress, machine.configuration.os.family == .linux {
            machine.notice = VMErrorInfo(
                title: "“\(machine.name)” has a new MAC address",
                message: "Another virtual machine has its old one. If “\(machine.name)” comes up without a network, set \(edited.networkInterfaces[0].macAddress) in its network settings. `swiftvm ssh \(machine.configuration.ssh.alias) --vsock` gets you in without one."
            )
        }
    }

    private func settleNetworkOnceStopped(_ machine: VirtualMachine, sharing shared: (macAddress: Bool, address: Bool)) {
        guard machinesToSettle.updateValue(shared, forKey: machine.id) == nil else { return }
        withObservationTracking {
            _ = machine.state
            _ = machine.activity
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.machinesToSettle[machine.id] = nil
                self?.settleNetwork(of: machine)
            }
        }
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
        networkManager?.defaultSubnet.firstAvailableAddress(excluding: addressesInUse())
    }

    private func macAddressesInUse(by machines: [VirtualMachine]? = nil) -> Set<MACAddress> {
        Set((machines ?? library.machines).flatMap(\.configuration.networkInterfaces).compactMap { MACAddress($0.macAddress) })
    }

    /// The addresses on the default network that belong to machines, running or not.
    private func addressesInUse(by machines: [VirtualMachine]? = nil) -> Set<IPv4Address> {
        let used = (machines ?? library.machines).flatMap { machine in
            reservedInterfaces(of: machine).filter(\.usesSharedNetwork).compactMap { $0.ipv4Address.flatMap(IPv4Address.init) }
        }
        // A machine whose disk isn't connected comes back with the address it had.
        let away = library.unavailableMachines.flatMap { $0.ipv4Addresses.compactMap(IPv4Address.init) }
        return Set(used).union(away)
    }
}
