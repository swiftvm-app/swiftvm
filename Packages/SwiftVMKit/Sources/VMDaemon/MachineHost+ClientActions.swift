import Foundation
import SwiftVMProtocol
import VMCore

extension MachineHost {
    /// Validate selections from the state stream before dispatching even the commands shared with the CLI.
    func clientAction(_ request: ControlRequest) async throws -> ControlResponse? {
        // The CLI also accepts names. A stale selection in a window must never act on another
        // machine or snapshot whose name happens to be the missing ID.
        if request.interactive == true, request.machine != nil {
            let machine = try clientMachine(request)
            if let snapshot = request.snapshot {
                guard let id = UUID(uuidString: snapshot), machine.snapshots.contains(where: { $0.id == id }) else {
                    return .failure("The snapshot is no longer available.")
                }
            }
            if request.command == .usbAttach || request.command == .usbDetach {
                let devices = request.command == .usbAttach ? usb.devices : machine.usbDevices
                guard let id = request.usbDevice.flatMap(UInt64.init), devices.contains(where: { $0.id == id }) else {
                    return .failure("The USB device is no longer available.")
                }
            }
            if request.command == .delete, request.deletePermanently != settings.deletesMachinesPermanently {
                return .failure("The deletion setting changed. Confirm the deletion again.")
            }
        }
        if let id = request.itemID {
            let machine = try clientMachine(request)
            switch request.command {
            case .share:
                let readOnly = try request.switchValue()
                try machine.updateConfiguration {
                    guard let index = $0.sharedFolders.firstIndex(where: { $0.id == id }) else { return }
                    $0.sharedFolders[index].readOnly = readOnly
                }
            case .unshare:
                try machine.updateConfiguration { $0.sharedFolders.removeAll { $0.id == id } }
            case .unforward:
                try removePortForward(id, from: machine)
            case .eject:
                try await machine.ejectImage(id)
            default:
                return .failure("This command doesn't take an item ID.")
            }
            return ControlResponse(ok: true)
        }
        switch request.command {
        case .share where request.folders != nil:
            let machine = try clientMachine(request)
            let existing = Set(machine.configuration.sharedFolders.map(\.path))
            let folders = try await request.newFolders(excluding: existing)
            guard !isClosingDown, !isQuittingUnattended, library.machine(id: machine.id) === machine else {
                return .failure("The machine is no longer available for sharing.")
            }
            try machine.updateConfiguration { configuration in
                for folder in folders where !configuration.sharedFolders.contains(where: { $0.path == folder.path }) {
                    let name = URL(fileURLWithPath: folder.path, isDirectory: true).lastPathComponent
                    configuration.sharedFolders.append(.init(name: name, path: folder.path, readOnly: folder.readOnly))
                }
            }
        case .distributions, .scriptCatalog, .readSetupScript, .saveSetupScript, .makeScriptsDirectory, .validateSetup,
             .restoreImage, .detectWindowsISO, .inspectWindowsISO, .nameAvailable, .validateAccount:
            return try await creationChoice(request)
        case .addMachine:
            let url = try request.localURL()
            guard url.pathExtension == VMBundle.pathExtension else {
                return .failure("Choose a .swiftvm bundle.")
            }
            return success(try library.add(VMBundle(url: url)))
        case .forgetMachine:
            let url = try request.localURL()
            guard let machine = library.unavailableMachines.first(where: { $0.url.path == url.path }) else {
                return .failure("No unavailable machine at “\(url.path)”.")
            }
            library.forget(machine)
        case .dismissMessage:
            guard let id = request.messageID else { return .failure("Missing message ID.") }
            if request.machine != nil {
                let machine = try clientMachine(request)
                if machine.message?.id == id { machine.dismissMessage() }
            } else if generalError?.id == id {
                generalError = nil
            } else if templateProblem?.id == id {
                templateProblem = nil
            }
        case .dismissCreation:
            guard let id = request.creationID else { return .failure("Missing creation ID.") }
            if let creation = creations.first(where: { $0.id == id }) { dismiss(creation) }
        case .configure:
            guard let changes = request.changes else { return .failure("Missing machine settings.") }
            try configure(clientMachine(request), changes: changes)
        case .startRecovery:
            let machine = try clientMachine(request)
            guard machine.configuration.os.family == .macOS, machine.state == .stopped,
                  machine.activity == nil, !machine.isRestartPending else {
                return .failure("Start in Recovery needs a stopped macOS machine.")
            }
            await machine.start(inRecovery: true)
            if request.interactive != true, let error = machine.lastError { return .failure(error.message) }
        case .restartAtWindowSize:
            let machine = try clientMachine(request)
            guard machine.state == .running, machine.activity == nil, machine.startsAtDisplaySize,
                  machine.wantedDisplaySize != nil else {
                return .failure("“\(machine.name)” isn't ready to restart at the window's size.")
            }
            try machine.startAtWantedDisplaySize()
            await shutDown(machine, thenRestart: true)
        case .cancelMove:
            cancelMove(of: try clientMachine(request))
        case .cancelConversion:
            cancelConversion(of: try clientMachine(request))
        case .cancelTemplateSave:
            cancelTemplateSave(of: try clientMachine(request))
        case .installToolsAutomatically:
            let machine = try clientMachine(request)
            guard offersGuestTools(for: machine), !isInstallingGuestTools(on: machine) else {
                return .failure("Guest tools installation isn't available for “\(machine.name)” right now.")
            }
            installGuestToolsReportingResult(on: machine)
        case .quitDecision:
            guard let decision = request.decision else { return .failure("Missing quit decision.") }
            try await applyQuitDecision(decision)
        case .setMachinesDirectory:
            try setMachinesDirectory(request.folder())
        case .setTemplatesDirectory:
            try setTemplatesDirectory(request.folder())
        case .setDownloadsDirectory:
            try setDownloadsDirectory(request.folder())
        case .setDeletesMachinesPermanently:
            try settings.setDeletesMachinesPermanently(request.switchValue())
        case .setPrefersDXMT:
            try settings.setPrefersDXMT(request.switchValue())
        case .setSSHInclude:
            try setSSHIncludeInstalled(request.switchValue())
        case .refreshGraphics:
            await windowsGraphics.refresh()
        case .installD3DMetal:
            try await windowsGraphics.installD3DMetal(from: request.localURL())
        case .removeD3DMetal:
            try await windowsGraphics.removeD3DMetal()
        case .installRosetta:
            guard request.isOn == true else { return .failure("Confirm Apple's Rosetta license before installing.") }
            try await windowsGraphics.installRosetta()
        case .addRunner, .removeRunner:
            return try await changeRunners(request)
        case .makeRunnerImage:
            guard let image = request.runner?.image else { return .failure("Name the system to build an image of.") }
            try runnerImages.build(image)
        default:
            return nil
        }
        return ControlResponse(ok: true)
    }

    /// Check the selection against the folder on disk in case a template disappeared since the snapshot.
    func templateForEdit(_ identifier: String, interactive: Bool) throws -> VMTemplate {
        templates.load()
        let template = try findTemplate(identifier)
        if interactive, template.id != UUID(uuidString: identifier) {
            throw VMError.invalidConfiguration("The template is no longer available.")
        }
        return template
    }

    /// A client uses the ID from the snapshot. A stale ID must never fall back to another machine's name.
    private func clientMachine(_ request: ControlRequest) throws -> VirtualMachine {
        guard let id = request.machine.flatMap(UUID.init(uuidString:)), let machine = library.machine(id: id) else {
            throw VMError.invalidConfiguration("Choose a machine in the library by ID.")
        }
        return machine
    }
}

extension ControlRequest {
    /// An existing share may be on a disconnected drive. Only check the folders being added.
    @concurrent fileprivate func newFolders(excluding existing: Set<String>) async throws -> [ShareParameters] {
        let additions = (folders ?? []).filter { !existing.contains($0.path) }
        for folder in additions {
            var directory: ObjCBool = false
            guard folder.path.hasPrefix("/"), !folder.path.contains("\0"),
                  FileManager.default.fileExists(atPath: folder.path, isDirectory: &directory), directory.boolValue else {
                throw VMError.invalidConfiguration("“\(folder.path)” isn't a folder.")
            }
        }
        return additions
    }

    func localURL() throws -> URL {
        guard let location, location.hasPrefix("/"), !location.contains("\0") else {
            throw VMError.invalidConfiguration("Choose a file or folder by its absolute path.")
        }
        return URL(fileURLWithPath: location)
    }

    fileprivate func folder() throws -> URL? {
        try location == nil ? nil : localURL()
    }

    fileprivate func switchValue() throws -> Bool {
        guard let isOn else { throw VMError.invalidConfiguration("Missing on or off.") }
        return isOn
    }
}
