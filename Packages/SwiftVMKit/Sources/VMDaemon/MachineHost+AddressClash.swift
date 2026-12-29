import Foundation
import SwiftVMProtocol
import VMCore
import VMNetworking

/// Why a machine doesn't start: its guest could come up with the address of another that is running.
enum AddressClash: Error, LocalizedError {
    case sameCard(name: String, other: String)
    case addressInUse(name: String, other: String)
    case noAddressLeft(name: String)
    case unknown(name: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .sameCard(let name, let other):
            "“\(name)” has the MAC address of “\(other)”, which is running, so both would get the same network address. Shut down “\(other)” first."
        case .addressInUse(let name, let other):
            "“\(other)” is running with the network address that “\(name)” would get. Shut down “\(other)” first."
        case .noAddressLeft(let name):
            "macOS has no unused network addresses left, and could give “\(name)” that of a virtual machine that is running. \(Self.remedy(for: name))"
        case .unknown(let name, let reason):
            "SwiftVM can't tell which network addresses are in use, and “\(name)” could get that of a virtual machine that is running. \(Self.remedy(for: name)) (\(reason))"
        }
    }

    private static func remedy(for name: String) -> String {
        "Shut down all virtual machines, then start them again. “\(name)” has an address of its own from then on."
    }
}

extension MachineHost {
    /// How many addresses bootpd has to have left that it never leased before a machine without a
    /// reservation may start. It hands those out first, but doesn't go back to one it has passed, and
    /// machines that start at the same time take one each.
    private static let requiredUnusedAddresses = 8

    /// Two guests with the same card get the same address from any network, a bridged one included.
    func checkCard(of machine: VirtualMachine) throws {
        let cards = Set(machine.configuration.networkInterfaces.compactMap { MACAddress($0.macAddress) })
        let other = library.machines.first { other in
            other !== machine && other.state.isActive
                && other.configuration.networkInterfaces.contains { MACAddress($0.macAddress).map(cards.contains) == true }
        }
        if let other { throw AddressClash.sameCard(name: machine.name, other: other.name) }
    }

    /// Throws if the guest of `machine`, which is about to join `network`, could come up with an address
    /// that a guest there has.
    ///
    /// A machine with a reservation gets that address and no other. One without gets the address bootpd
    /// has on record for it, or else one that was never leased. Once there is none of those bootpd picks
    /// one whose lease has expired, and doesn't look whether it is reserved.
    func checkAddress(of machine: VirtualMachine, on network: VmnetNetwork) throws {
        guard let interface = machine.configuration.networkInterfaces.first, interface.usesSharedNetwork,
              let macAddress = MACAddress(interface.macAddress) else { return }
        let others = library.machines.filter { other in
            other !== machine && other.state.isActive && other.configuration.networkInterfaces.first?.usesSharedNetwork == true
        }

        // Only needed when a machine without a reservation is involved, or saved memory.
        var known: [DHCPLeases.Lease]?
        func leases() throws -> [DHCPLeases.Lease] {
            if let known { return known }
            do {
                let read = try DHCPLeases.read(from: leasesURL).filter { network.subnet.contains($0.address) }
                known = read
                return read
            } catch {
                throw AddressClash.unknown(name: machine.name, reason: error.localizedDescription)
            }
        }
        func hasUnusedAddresses() throws -> Bool {
            let used = Set(try leases().map(\.address)).union(network.reservations.values)
            return network.subnet.dynamicAddresses.lazy.filter { !used.contains(IPv4Address(rawValue: $0)) }
                .prefix(Self.requiredUnusedAddresses).count == Self.requiredUnusedAddresses
        }

        var resumed: Set<IPv4Address>?
        if machine.state == .restoring {
            // The guest carries on with the address it had, whatever is reserved for it by now.
            let suspended = try? FileManager.default.attributesOfItem(atPath: machine.bundle.savedStateURL.path)[.modificationDate] as? Date
            let then = UInt64(max((suspended ?? .distantPast).timeIntervalSince1970, 0))
            // Leases that can't be read are no reason to keep a guest from resuming on its own.
            let leased = others.isEmpty ? (try? leases()) ?? [] : try leases()
            resumed = Set(leased.filter { $0.belongs(to: macAddress) && $0.expiry > then }.map(\.address))
                .union([interface.ipv4Address.flatMap(IPv4Address.init)].compactMap(\.self))
        }
        resumedAddresses[machine.id] = resumed
        guard !others.isEmpty else { return }

        let reserved = network.reservations[macAddress]
        var addresses = Set([reserved].compactMap(\.self))
        if reserved == nil {
            addresses.formUnion(try leases().filter { $0.belongs(to: macAddress) }.map(\.address))
        }
        let canGetAnyAddress = addresses.isEmpty
        addresses.formUnion(resumed ?? [])

        for other in others {
            let held = try addressesHeld(by: other, on: network, leases: leases)
            if !held.isDisjoint(with: addresses) {
                throw AddressClash.addressInUse(name: machine.name, other: other.name)
            }
            // It has yet to get an address, which can be any.
            if held.isEmpty, try !hasUnusedAddresses() { throw AddressClash.noAddressLeft(name: machine.name) }
        }
        if canGetAnyAddress, try !hasUnusedAddresses() { throw AddressClash.noAddressLeft(name: machine.name) }
    }

    /// The addresses that a running machine has or will come up with, empty while that can't be told.
    private func addressesHeld(
        by machine: VirtualMachine, on network: VmnetNetwork, leases: () throws -> [DHCPLeases.Lease]
    ) rethrows -> Set<IPv4Address> {
        let observed = observedAddresses[machine.id].flatMap(IPv4Address.init)
        var held = Set([observed].compactMap(\.self))
        guard let macAddress = machine.configuration.networkInterfaces.first.flatMap({ MACAddress($0.macAddress) }) else { return held }
        if let reserved = network.reservations[macAddress] {
            // Until the guest answers, what was observed can be the lease of a deleted machine that had the
            // same host name. One of its own counts: a guest that was resumed carries on with that address.
            if let observed, observed != reserved, observed.description != lastSeenAddresses[machine.id],
               try !leases().contains(where: { $0.address == observed && $0.belongs(to: macAddress) }) {
                held = []
            }
            held.insert(reserved)
        } else {
            held.formUnion(try leases().filter { $0.belongs(to: macAddress) }.map(\.address))
        }
        // What was observed can be a guess, for instance the reserved address before the guest has moved to it.
        if observed == nil || observed?.description != lastSeenAddresses[machine.id] {
            held.formUnion(resumedAddresses[machine.id] ?? [])
        }
        return held
    }

    /// The addresses on the live network that running machines have or may have, whether they are reserved
    /// for them or not.
    func addressesHeldByRunningMachines(on network: VmnetNetwork) -> Set<IPv4Address> {
        // Left out if they can't be read: a machine that is given one of these is checked again as it starts.
        let leases = ((try? DHCPLeases.read(from: leasesURL)) ?? []).filter { network.subnet.contains($0.address) }
        return library.machines.filter(\.state.isActive).reduce(into: []) { held, machine in
            held.formUnion(addressesHeld(by: machine, on: network) { leases })
            // One that the guest only may have is left out as well: there are others to give away.
            if let observed = observedAddresses[machine.id].flatMap(IPv4Address.init) { held.insert(observed) }
        }
    }
}
