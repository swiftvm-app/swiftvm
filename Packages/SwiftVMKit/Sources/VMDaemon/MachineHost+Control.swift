import Foundation
import Installers
import SwiftVMProtocol
import VMCore
import VMNetworking

/// Handles requests from the `swiftvm` command-line tool.
extension MachineHost {
    func handle(_ request: ControlRequest) async -> ControlResponse {
        // A malformed job invalidates the whole request, even when the command doesn't use it.
        if let value = request.job, await value.guestJob() == nil { return .failure("The request couldn't be understood.") }
        guard !isQuittingUnattended, !isClosingDown else { return .failure("\(AppIdentity.current.name) is quitting.") }
        do {
            if let response = try await clientAction(request) { return response }
        } catch {
            return .failure(error.localizedDescription)
        }
        switch request.command {
        case .hello:
            return hello(request)
        case .list:
            if let identifier = request.machine {
                guard let machine = findMachine(identifier) else { return notFound(identifier) }
                return success(machine)
            }
            // A machine being created holds its name, so it is listed too, with how far it has got.
            return ControlResponse(
                ok: true, machines: library.machines.map { summary(of: $0) }, creations: creations.map { summary(of: $0) }
            )
        case .info:
            guard let identifier = request.machine else { return .failure("Missing machine name.") }
            guard let machine = findMachine(identifier) else { return notFound(identifier) }
            return details(machine)
        case .networkInterfaces:
            return ControlResponse(
                ok: true,
                note: BridgedNetworking.isEntitled ? nil : BridgedNetworking.Failure.notEntitled.localizedDescription,
                networkInterfaces: BridgedNetworking.interfaces.map { .init(identifier: $0.id, name: $0.name) }
            )
        case .create, .createWithSSHIdentity, .createFromForm:
            guard let parameters = request.create else { return .failure("Missing creation parameters.") }
            if let problem = parameters.sshIdentityProblem { return .failure(problem) }
            guard (request.command == .createWithSSHIdentity) == parameters.hasExplicitSSHIdentity else {
                return .failure("Explicit SSH selection requires an identity and the create-with-ssh-identity command.")
            }
            return await createMachine(parameters, fromForm: request.command == .createFromForm)
        case .usbList:
            guard usb.availability == .available else {
                return .failure(USBPassthrough.Failure.unavailable(usb.availability).localizedDescription)
            }
            let devices = usb.devices.map { summary(of: $0) }
            return ControlResponse(ok: true, note: devices.isEmpty ? USBDevicesHint.howToGiveOne : nil, usbDevices: devices)
        case .scripts:
            var distribution: LinuxDistribution?
            if let system = request.system {
                guard let found = DistributionCatalog.quickCreate.first(where: { $0.id == system.lowercased() }) else {
                    let available = DistributionCatalog.quickCreate.map(\.id).joined(separator: ", ")
                    return .failure("Unknown Linux image “\(system)”. Available: \(available).")
                }
                distribution = found
            }
            let listing = SetupScriptCatalog.listing(in: scriptsDirectory)
            let scripts = listing.scripts.filter { script in distribution.map(script.supports) ?? true }.map { script in
                SetupScriptSummary(
                    id: script.id, name: script.name, summary: script.summary, category: script.category, systems: script.systems,
                    minimumMemoryGigabytes: script.minimumMemoryGigabytes, minimumDiskGigabytes: script.minimumDiskGigabytes,
                    isBuiltIn: script.origin == .builtIn
                )
            }
            // Where a script of one's own goes, and which of the files there aren't taken for one.
            let folder = (scriptsDirectory.path as NSString).abbreviatingWithTildeInPath
            let skipped = listing.skipped.map { "Not a setup script: \($0.fileName). \($0.reason)" }
            let note = (["Your own scripts go in \(folder)."] + skipped).joined(separator: "\n")
            return ControlResponse(ok: true, note: note, setupScripts: scripts)
        case .templates:
            // One may have been put in the folder by hand since it was last read.
            templates.load()
            return templatesResponse()
        case .deleteTemplate, .renameTemplate:
            guard let identifier = request.template else { return .failure("Missing template name.") }
            let newName = request.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard request.command != .renameTemplate || !newName.isEmpty else {
                return .failure("Missing the template's new name.")
            }
            templates.load()
            do {
                let template = try findTemplate(identifier)
                if request.fromSnapshot == true, template.id != UUID(uuidString: identifier) {
                    return .failure("The template is no longer available.")
                }
                if request.command == .renameTemplate {
                    try templates.rename(template, to: newName)
                } else {
                    try templates.remove(template, movingToTrash: true)
                }
            } catch {
                return .failure(error.localizedDescription)
            }
            return templatesResponse()
        case .quit:
            if let problem = quitUnattended(cancellingCreations: request.cancelsCreations == true) {
                return .failure(problem)
            }
            return ControlResponse(ok: true)
        default:
            break
        }

        guard let identifier = request.machine else { return .failure("Missing machine name.") }
        // An empty script variable must not select the first machine without an SSH alias.
        if request.command == .shutdownOnce, identifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .failure("Missing machine name.")
        }
        // `wait` right after `create`, which was cut short or ran in the background, finds a machine
        // that is still being installed: it waits for that too.
        let startedWaiting = ContinuousClock.now
        if request.command == .wait, let creation = creationRatherThanMachine(identifier) {
            guard creation.errorMessage == nil else { return notFound(identifier) }
            if let problem = await waitForCreation(creation, timeout: request.waitTimeout) {
                return .failure(problem)
            }
        }
        // Deleting a machine that is still being created calls the creation off, as its row's button in
        // the menu bar panel does, and one that failed is cleared away. Either way its name is free again.
        if request.command == .delete, let creation = creationRatherThanMachine(identifier) {
            let note = creation.errorMessage == nil
                ? "Cancelled creating “\(creation.name)”."
                : "Cleared “\(creation.name)”, which couldn't be created."
            dismiss(creation)
            return ControlResponse(ok: true, note: note)
        }
        guard let machine = findMachine(identifier) else { return notFound(identifier) }
        if request.fromSnapshot != true, request.command != .shutdownOnce { machine.lastError = nil }

        switch request.command {
        case .start:
            await machine.start()
        case .shutdownOnce:
            guard let raw = request.shutdownMechanism, let mechanism = ShutdownMechanism(rawValue: raw) else {
                return .failure("Choose one shutdown mechanism: agent or power-button.")
            }
            let timeout = request.timeout ?? ControlRequest.defaultShutdownTimeout
            guard ControlRequest.isValidShutdownTimeout(timeout) else {
                return .failure("Shutdown observation needs a timeout greater than zero and at most 86400 seconds.")
            }
            let result = await machine.shutDownOnce(using: mechanism, timeout: .seconds(timeout))
            return ControlResponse(ok: true, machines: [summary(of: machine)], shutdown: .init(
                delivery: result.delivery.rawValue, observedState: result.state.rawValue, timedOut: result.timedOut,
                requestError: result.requestError
            ))
        case .stop:
            if request.fromSnapshot == true {
                await shutDown(machine, activatingApp: true)
                return success(machine)
            }
            let request = await shutDown(machine)
            // The machine goes back to running when the guest doesn't act on the request.
            _ = await waitForState(of: machine, timeout: .seconds(90), where: { $0 != .stopping })
            guard machine.state == .stopped else {
                if request == .powerButton, machine.configuration.asksBeforeShuttingDown {
                    return .failure("“\(machine.name)” asks for confirmation on its screen before it shuts down, and nobody answered. Answer it in the machine's window, or use force-stop to stop it immediately.\(guestToolsHint(for: machine))")
                }
                return .failure("“\(machine.name)” didn't shut down in time. Use force-stop to stop it immediately.")
            }
        case .forceStop:
            await machine.forceStop()
        case .suspend:
            await machine.suspend()
        case .pause:
            await machine.pause()
        case .resume:
            await machine.resume()
        case .restart:
            guard machine.state == .running else { return .failure("“\(machine.name)” isn't running.") }
            if request.fromSnapshot == true {
                await shutDown(machine, thenRestart: true, activatingApp: true)
                return success(machine)
            }
            let runs = machine.startCount
            let request = await shutDown(machine, thenRestart: true)
            // Wait for the guest to go down and come back up. Its state alone doesn't say: a guest that
            // shuts down at once is running again between two looks.
            let deadline = ContinuousClock.now + .seconds(150)
            while machine.startCount == runs || machine.state != .running {
                if machine.startCount == runs, machine.state == .running {
                    // Still the same run: the guest was asked and has let the request pass.
                    if request == .powerButton, machine.configuration.asksBeforeShuttingDown {
                        return .failure("“\(machine.name)” asks for confirmation on its screen before it restarts, and nobody answered. Answer it in the machine's window.\(guestToolsHint(for: machine))")
                    }
                    return .failure("“\(machine.name)” didn't shut down in time, so it wasn't restarted.")
                }
                // It failed to start again, which the error says better than this could.
                guard machine.lastError == nil else { break }
                if machine.state == .stopped, !machine.isRestartPending {
                    // The guest couldn't be asked and was stopped outright, which is no restart.
                    return .failure("“\(machine.name)” was stopped and didn't start again.")
                }
                guard ContinuousClock.now < deadline else {
                    return .failure("“\(machine.name)” didn't come back up in time.")
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        case .open:
            guard let showMachine else { return .failure("Opening a window needs the SwiftVM app.") }
            guard showMachine(machine, false) else {
                return .failure("\(AppIdentity.current.name) has only just opened and can't show a window yet. Try again in a moment.")
            }
        case .delete:
            if request.fromSnapshot == true, request.deletePermanently != settings.deletesMachinesPermanently {
                return .failure("The deletion setting changed. Confirm the deletion again.")
            }
            guard !machine.state.isActive else { return .failure("Stop “\(machine.name)” before deleting it.") }
            let summary = summary(of: machine)
            do {
                try remove(machine)
            } catch {
                return .failure(error.localizedDescription)
            }
            return ControlResponse(ok: true, machines: [summary])
        case .share:
            guard let share = request.share else { return .failure("Missing folder path.") }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: share.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                return .failure("“\(share.path)” isn't a folder.")
            }
            changeConfiguration(of: machine) { configuration in
                if let index = configuration.sharedFolders.firstIndex(where: { $0.path == share.path }) {
                    configuration.sharedFolders[index].readOnly = share.readOnly
                } else {
                    let name = URL(fileURLWithPath: share.path).lastPathComponent
                    configuration.sharedFolders.append(SharedFolder(name: name, path: share.path, readOnly: share.readOnly))
                }
            }
        case .unshare:
            guard let share = request.share else { return .failure("Missing folder path.") }
            guard machine.configuration.sharedFolders.contains(where: { $0.path == share.path }) else {
                return .failure("“\(share.path)” isn't shared with “\(machine.name)”.")
            }
            changeConfiguration(of: machine) { $0.sharedFolders.removeAll { $0.path == share.path } }
        case .attach:
            guard let drive = request.drive else { return .failure("Missing disk image.") }
            do {
                try await machine.attachImage(RemovableImage(url: URL(fileURLWithPath: drive.path), readOnly: drive.readOnly))
            } catch {
                return .failure(error.localizedDescription)
            }
            return details(machine)
        case .eject:
            guard let drive = request.drive else { return .failure("Missing disk image.") }
            let images = machine.configuration.removableImages
            // A full path names one image; a bare file name is enough when only one image has it.
            let matches = drive.path.contains("/")
                ? images.filter { $0.path == drive.path }
                : images.filter { $0.name == drive.path }
            guard let image = matches.first else {
                return .failure("“\(drive.path)” isn't attached to “\(machine.name)”.")
            }
            guard matches.count == 1 else {
                return .failure("More than one attached image is called “\(drive.path)”. Give its full path.")
            }
            do {
                try await machine.ejectImage(image.id)
            } catch {
                return .failure(error.localizedDescription)
            }
            return details(machine)
        case .forward:
            guard let parameters = request.forward else { return .failure("Missing port.") }
            let forward = PortForward(
                transport: parameters.udp ? .udp : .tcp, hostPort: parameters.hostPort,
                guestPort: parameters.guestPort ?? parameters.hostPort, allowsOtherDevices: parameters.allowsOtherDevices
            )
            do {
                try addPortForward(forward, to: machine)
            } catch {
                return .failure(error.localizedDescription)
            }
            // The editor shows binding failures on the saved forward as its status changes.
            if request.fromSnapshot != true, machine.state == .running {
                let deadline = ContinuousClock.now + .seconds(3)
                while portForwarder.statuses[forward.id] ?? .starting == .starting, ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                if case .failed(let reason) = portForwarder.statuses[forward.id] {
                    return .failure("The forward was added, but the port isn't open: \(reason) SwiftVM keeps trying while “\(machine.name)” runs.")
                }
            }
            return details(machine)
        case .unforward:
            guard let parameters = request.forward else { return .failure("Missing port.") }
            let transport: PortForward.TransportProtocol = parameters.udp ? .udp : .tcp
            let forwards = machine.configuration.networkInterfaces.flatMap(\.portForwards)
            guard let forward = forwards.first(where: { $0.hostPort == parameters.hostPort && $0.transport == transport }) else {
                return .failure("“\(machine.name)” doesn't forward \(transport.rawValue.uppercased()) port \(parameters.hostPort).")
            }
            do {
                try removePortForward(forward.id, from: machine)
            } catch {
                return .failure(error.localizedDescription)
            }
            return details(machine)
        case .network:
            do {
                if request.networkMode != "mac", request.macAddress != nil {
                    return .failure("Use swiftvm network <machine> mac <address> to change the MAC address.")
                }
                switch request.networkMode {
                case "shared":
                    guard request.bridgedInterfaceIdentifier == nil else {
                        return .failure("Shared networking doesn't take a host interface.")
                    }
                    try setNetwork(of: machine, bridgedTo: nil)
                case "bridged":
                    guard let identifier = request.bridgedInterfaceIdentifier, !identifier.isEmpty else {
                        return .failure("Choose a host interface from swiftvm network-interfaces.")
                    }
                    try setNetwork(of: machine, bridgedTo: identifier)
                case "mac":
                    guard let address = request.macAddress, request.bridgedInterfaceIdentifier == nil else {
                        return .failure("Give a MAC address, without a host interface.")
                    }
                    try setMACAddress(address, for: machine)
                default:
                    return .failure("Choose shared or bridged networking, or mac to set the MAC address.")
                }
                return details(machine)
            } catch {
                return .failure(error.localizedDescription)
            }
        case .plug, .unplug:
            guard !machine.configuration.networkInterfaces.isEmpty else {
                return .failure("“\(machine.name)” has no network interface.")
            }
            // In between states the change would be written down and not reach the guest.
            guard !machine.state.isTransitioning else {
                return .failure("“\(machine.name)” is busy starting up or shutting down. Try again in a moment.")
            }
            changeConfiguration(of: machine) { $0.networkInterfaces[0].isConnected = request.command == .plug }
        case .installTools:
            do {
                if request.usesDisc == true {
                    let disc = try await guestToolsInstallation.perform(for: machine.id, named: machine.name) {
                        try await attachGuestToolsDisc(to: machine)
                    }
                    var response = details(machine)
                    let alias = machine.configuration.ssh.alias
                    if machine.configuration.os.family == .windows {
                        response.note = """
                            The guest tools disc and the drivers for virtual machines are plugged into “\(machine.name)”. \(guestToolsInstallCommand(for: machine)) Restart Windows afterwards, so that its display follows the window.
                            """
                        return response
                    }
                    response.note = """
                        The guest tools disc is plugged into “\(machine.name)”. To install from it, run this in the guest:

                            \(guestToolsInstallCommand(for: machine))

                        Afterwards, eject the disc: swiftvm eject \(alias.isEmpty ? machine.id.uuidString : alias) "\(disc.name)"
                        """
                    return response
                }
                try await installGuestTools(on: machine, password: request.password)
                // The password that installed them also lets them read the desktop.
                if machine.configuration.os.family == .macOS, let password = request.password, !password.isEmpty {
                    do {
                        try await allowAutomation(on: machine, password: password, sessionPatience: .seconds(120))
                    } catch {
                        // The tools are in. What they may do on the desktop is for later.
                        var response = details(machine)
                        response.note = "macOS in “\(machine.name)” doesn't let the guest tools read its desktop yet: \(Self.explanation(of: error, for: machine)) `swiftvm control \(machine.configuration.ssh.alias) allow --password <password>` tries again."
                        return response
                    }
                }
            } catch let error as ProcessRunner.Failure {
                if let complaint = LinuxGuestAgent.installerComplaint(in: error) {
                    // The installer ran and gave up; from the disc it would give up the same way.
                    return .failure("The guest tools couldn't be installed in “\(machine.name)”: \(complaint).")
                }
                // What went wrong is in the last thing that was said: ssh and sudo lead up to it.
                let reason = error.output.standardError.split(whereSeparator: \.isNewline).last
                    .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
                let detail = reason.isEmpty ? "" : " (\(reason))"
                if machine.configuration.os.family == .macOS {
                    let advice = request.password == nil
                        ? "Give the password with --password <password>, or install from inside the guest with `swiftvm install-tools <machine> --disc`."
                        : "To install from inside the guest instead, use `swiftvm install-tools <machine> --disc`."
                    return .failure("The guest tools couldn't be installed over SSH, which takes key sign-in and the account's password\(detail). \(advice)")
                }
                return .failure("The guest tools couldn't be installed over SSH, which takes key sign-in and sudo without a password\(detail). To install from inside the guest instead, use `swiftvm install-tools <machine> --disc`.")
            } catch {
                return .failure(error.localizedDescription)
            }
            return details(machine)
        case .shareClipboard:
            guard let isOn = request.isOn else { return .failure("Missing on or off.") }
            // Linux on Apple's backend shares through a device, which must be there from the start.
            // On QEMU the guest agent is simply told, or no longer told, like macOS and Windows.
            guard machine.configuration.os.family != .linux || machine.configuration.engine == .qemu || machine.state == .stopped
                || machine.configuration.clipboard.isShared == isOn
            else {
                return .failure("Shut down “\(machine.name)” first: this guest shares the clipboard through a device, which can't be added or taken away while it is up or suspended.")
            }
            changeConfiguration(of: machine) { $0.clipboard.isShared = isOn }
            if machine.lastError == nil {
                return details(machine)
            }
        case .usbAttach, .usbDetach, .usbAuto:
            guard let wanted = request.usbDevice, !wanted.isEmpty else { return .failure("Missing USB device.") }
            do {
                switch request.command {
                case .usbAttach:
                    // In a copy that has no USB devices at all, that says more than "no such device".
                    guard usb.availability == .available else { throw USBPassthrough.Failure.unavailable(usb.availability) }
                    try await usb.attach(try findUSBDevice(wanted, among: usb.devices, preferringFree: true), to: machine)
                case .usbDetach:
                    guard !machine.usbDevices.matching(wanted).isEmpty else {
                        return .failure("“\(wanted)” isn't attached to “\(machine.name)”.")
                    }
                    try await usb.detach(try findUSBDevice(wanted, among: machine.usbDevices), from: machine)
                default:
                    guard let isOn = request.isOn else { return .failure("Missing on or off.") }
                    let rules = machine.configuration.usb.autoConnect
                    if !isOn, let rule = rules.first(where: { $0.id == wanted.lowercased() || $0.name.lowercased() == wanted.lowercased() }) {
                        // A rule can be taken back while its device is somewhere else.
                        try machine.updateConfiguration { $0.usb.autoConnect.removeAll { $0.id == rule.id } }
                    } else {
                        guard usb.availability == .available else { throw USBPassthrough.Failure.unavailable(usb.availability) }
                        let device = try findUSBDevice(wanted, among: usb.devices, anyOfOneMake: true)
                        try usb.setConnectsAutomatically(isOn, device, to: machine)
                        if isOn, machine.state == .running {
                            // The machine takes a device that is free a moment from now. Wait for that,
                            // so that the answer shows it.
                            let deadline = ContinuousClock.now + .seconds(2)
                            while usb.devices.contains(where: { $0.id == device.id }), usb.holder(of: device.id) == nil,
                                  ContinuousClock.now < deadline {
                                try? await Task.sleep(for: .milliseconds(50))
                            }
                        }
                    }
                }
            } catch {
                return .failure(error.localizedDescription)
            }
            return details(machine)
        case .automation:
            guard let isOn = request.isOn else { return .failure("Missing on or off.") }
            changeConfiguration(of: machine) { $0.automation.isAllowed = isOn }
            if machine.lastError == nil {
                return details(machine)
            }
        case .lock:
            guard let isOn = request.isOn else { return .failure("Missing on or off.") }
            do {
                if isOn {
                    try await machine.lock()
                } else {
                    guard let password = request.password, !password.isEmpty else {
                        return .failure("Unlocking takes the password of an account that administers the guest. Give it with --password <password>.")
                    }
                    try await machine.unlock(password: password)
                }
            } catch {
                return .failure(Self.explanation(of: error, for: machine))
            }
            return details(machine)
        case .allowAccessibility:
            guard let password = request.password, !password.isEmpty else {
                return .failure("macOS takes this from someone who knows the account's password. Give it with --password <password>.")
            }
            do {
                try await allowAutomation(on: machine, password: password)
            } catch {
                return .failure(Self.explanation(of: error, for: machine))
            }
            return details(machine)
        case .wait:
            let left = request.waitTimeout - (ContinuousClock.now - startedWaiting)
            if let problem = await waitUntilReady(machine, timeout: max(left, .zero)) {
                return .failure(problem)
            }
        case .discardState:
            guard machine.state == .suspended else { return .failure("“\(machine.name)” isn't suspended.") }
            machine.discardSavedState()
        case .compression:
            guard let isOn = request.isOn else { return .failure("Missing on or off.") }
            do {
                try await setDiskCompression(of: machine, enabled: isOn)
            } catch is CancellationError {
                if request.fromSnapshot == true { return success(machine) }
                return .failure("Converting the disk of “\(machine.name)” was called off. It is as it was.")
            } catch {
                return .failure(error.localizedDescription)
            }
        case .resize:
            guard let gigabytes = request.diskGigabytes, gigabytes > 0 else { return .failure("Missing disk size.") }
            guard gigabytes <= HostResources.maximumDiskGigabytes else {
                return .failure("\(gigabytes) GB is more than a disk can have (\(HostResources.maximumDiskGigabytes) GB). The size is in GB.")
            }
            do {
                try await resizeDisk(of: machine, to: UInt64(gigabytes) * HostResources.gibibyte)
            } catch {
                return .failure(error.localizedDescription)
            }
        case .clone, .cloneCopyOnWrite:
            do {
                return success(try await duplicate(machine, named: request.name, requiresCopyOnWrite: request.command == .cloneCopyOnWrite))
            } catch {
                return .failure(error.localizedDescription)
            }
        case .move:
            guard let location = request.location, location.hasPrefix("/") else { return .failure("Missing the folder to move to.") }
            do {
                try await move(machine, to: URL(fileURLWithPath: location, isDirectory: true))
            } catch is CancellationError {
                return .failure("Moving “\(machine.name)” was called off. It is where it was.")
            } catch {
                return .failure(error.localizedDescription)
            }
            return details(machine)
        case .snapshot:
            do {
                try await machine.takeSnapshot(named: request.name)
            } catch {
                return .failure(error.localizedDescription)
            }
            // The guest is resumed afterwards; if that failed, say so rather than report success.
            if request.fromSnapshot != true, let error = machine.lastError {
                machine.lastError = nil
                return .failure("The snapshot was taken, but: \(error.title): \(error.message)")
            }
            return snapshots(of: machine)
        case .snapshots:
            return snapshots(of: machine)
        case .revert, .deleteSnapshot, .renameSnapshot:
            guard let identifier = request.snapshot else { return .failure("Missing snapshot name.") }
            let newName = request.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard request.command != .renameSnapshot || !newName.isEmpty else {
                return .failure("Missing the snapshot's new name.")
            }
            let found = findSnapshot(identifier, of: machine)
            guard case .success(let snapshot) = found else {
                if case .failure(let problem) = found { return .failure(problem.message) }
                return .failure("No such snapshot.")
            }
            do {
                if request.command == .revert {
                    try await machine.revert(to: snapshot)
                } else if request.command == .renameSnapshot {
                    try machine.renameSnapshot(snapshot, to: newName)
                    return snapshots(of: machine)
                } else {
                    try machine.deleteSnapshot(snapshot)
                    return snapshots(of: machine)
                }
            } catch {
                return .failure(error.localizedDescription)
            }
        case .saveTemplate:
            var snapshot: VMSnapshot?
            if let identifier = request.snapshot {
                switch findSnapshot(identifier, of: machine) {
                case .success(let found): snapshot = found
                case .failure(let problem): return .failure(problem.message)
                }
            }
            do {
                try await saveTemplate(of: machine, at: snapshot, named: request.name)
            } catch is CancellationError {
                if request.fromSnapshot == true { return templatesResponse() }
                return .failure("Saving “\(machine.name)” as a template was called off.")
            } catch {
                return .failure(error.localizedDescription)
            }
            return templatesResponse()
        default:
            break
        }

        if request.fromSnapshot == true { return success(machine) }
        // The command-line caller gets the error, so don't also raise an alert in the app.
        if let error = machine.lastError {
            machine.lastError = nil
            return .failure("\(error.title): \(error.message)")
        }
        return success(machine)
    }

    /// What to add to the news that a guest asked on its screen instead of shutting down: with the
    /// guest tools it wouldn't have. Nothing for a guest that has them and whose agent didn't answer.
    private func guestToolsHint(for machine: VirtualMachine) -> String {
        machine.agent.isConnected ? "" : " With the guest tools it does so without asking: swiftvm install-tools."
    }

    private func changeConfiguration(of machine: VirtualMachine, _ body: (inout VMConfiguration) -> Void) {
        do {
            try machine.updateConfiguration(body)
        } catch {
            machine.lastError = VMErrorInfo(title: "Couldn't change “\(machine.name)”", message: error.localizedDescription)
        }
    }
}
