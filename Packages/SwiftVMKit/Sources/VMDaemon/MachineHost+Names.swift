import SSHIntegration
import VMCore

extension MachineHost {
    /// The SSH aliases that are spoken for: those of the machines, also of the ones being prepared and
    /// the ones whose disk isn't connected, which come back with theirs.
    private func takenAliases(besides machine: VirtualMachine? = nil) -> Set<String> {
        Set(library.machines.filter { $0.id != machine?.id }.map(\.configuration.ssh.alias))
            .union(library.unavailableMachines.compactMap(\.sshAlias))
            .union(reservedAliases)
    }

    /// An SSH alias derived from `name` that no other machine uses.
    public func uniqueAlias(for name: String) -> String {
        SSHAlias.unique(SSHAlias.slug(from: name), avoiding: takenAliases())
    }

    /// Keeps an alias for a machine that isn't in the library yet, until its caller releases it.
    public func reserveAlias(for name: String) -> String {
        let alias = uniqueAlias(for: name)
        reservedAliases.insert(alias)
        return alias
    }

    public func releaseAlias(_ alias: String) {
        reservedAliases.remove(alias)
    }

    /// Gives a machine another SSH name: what `ssh` and `swiftvm` reach it by. Whatever is typed is made
    /// into a name that SSH takes, as a machine's name is when it is created.
    ///
    /// - Returns: The name the machine has now.
    @discardableResult
    public func setSSHAlias(_ text: String, for machine: VirtualMachine) throws -> String {
        let alias = SSHAlias.slug(from: text)
        let previous = machine.configuration.ssh.alias
        guard alias != previous else { return previous }
        guard !takenAliases(besides: machine).contains(alias) else {
            throw VMError.invalidConfiguration("Another virtual machine is reached as “\(alias)” already.")
        }
        try machine.updateConfiguration { $0.ssh.alias = alias }
        // A host key is kept under the name. The old name's is of no use any more, and one that an
        // earlier machine left under the new name would turn this machine away.
        for name in [previous, alias] where !name.isEmpty {
            sshWriter.forgetHostKey(for: name)
        }
        return alias
    }

    /// Whether a machine or an in-progress creation already uses `name`. A machine whose disk isn't
    /// connected keeps its name too.
    public func isNameTaken(_ name: String) -> Bool {
        let lowered = name.lowercased()
        return library.machines.contains { $0.name.lowercased() == lowered }
            || library.unavailableMachines.contains { $0.name.lowercased() == lowered }
            || creationNames().contains { $0.lowercased() == lowered }
    }
}
