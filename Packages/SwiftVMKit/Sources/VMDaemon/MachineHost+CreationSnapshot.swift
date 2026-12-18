import SwiftVMProtocol

extension MachineHost {
    public func snapshot(of creation: MachineCreation) -> CreationSnapshot {
        CreationSnapshot(
            id: creation.id, name: creation.name, os: creation.os, status: creation.status,
            fraction: creation.fraction, errorMessage: creation.errorMessage, machineID: creation.machineID
        )
    }
}
