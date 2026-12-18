import Foundation
import SwiftVMProtocol
import Testing

@Suite struct ClientActionCodingTests {
    @Test func clientActions() throws {
        let id = "7B0C8D56-3A8E-4B43-9C0E-0C5E7B2B8A11"
        let message = UUID(uuidString: "0D501723-ECC6-4BC6-B65F-0D9A49C3F7BC")!
        var edit = ControlRequest.ConfigurationChanges()
        edit.name = "Work"
        edit.cpuCount = 4
        edit.memoryGigabytes = 8
        edit.automaticallyResizes = false
        edit.widthInPixels = 1920
        edit.heightInPixels = 1200
        edit.outputEnabled = true
        edit.inputEnabled = false
        edit.capturesSystemKeys = true
        edit.sshAlias = "work"
        edit.sshUser = "username"
        edit.sshPort = 2222
        edit.secureBoot = true
        edit.rosetta = false
        edit.nestedVirtualization = true
        edit.sharesClipboard = false
        edit.allowsAutomation = true
        edit.bridgedInterfaceIdentifier = "en0"
        edit.macAddress = "02:01:02:03:04:05"
        edit.usbDevice = "0781:5581"
        edit.connectsAutomatically = false
        var windows = ControlRequest.ConfigurationChanges()
        windows.tpm = true
        let requests: [ControlRequest] = [
            .init(command: .start, machine: id, fromSnapshot: true),
            .init(command: .delete, machine: id, fromSnapshot: true, deletePermanently: false),
            .init(command: .configure, machine: id, changes: edit),
            .init(command: .configure, machine: id, changes: windows),
            .init(command: .share, machine: id, folders: [.init(path: "/Projects", readOnly: true)]),
            .init(command: .share, machine: id, isOn: false, itemID: message),
            .init(command: .unshare, machine: id, itemID: message),
            .init(command: .eject, machine: id, itemID: message),
            .init(command: .unforward, machine: id, itemID: message),
            .init(command: .startRecovery, machine: id),
            .init(command: .restartAtWindowSize, machine: id),
            .init(command: .addMachine, location: "/VMs/Work.swiftvm"),
            .init(command: .forgetMachine, location: "/VMs/Away.swiftvm"),
            .init(command: .dismissMessage, machine: id, messageID: message),
            .init(command: .dismissMessage, messageID: message),
            .init(command: .dismissCreation, creationID: message),
            .init(command: .cancelMove, machine: id),
            .init(command: .cancelConversion, machine: id),
            .init(command: .cancelTemplateSave, machine: id),
            .init(command: .installToolsAutomatically, machine: id),
            .init(command: .quitDecision, decision: .leaveRunning),
            .init(command: .quitDecision, decision: .suspend),
            .init(command: .quitDecision, decision: .shutDown),
            .init(command: .setMachinesDirectory, location: "/VMs"),
            .init(command: .setTemplatesDirectory, location: "/Templates"),
            .init(command: .setDownloadsDirectory, location: "/Downloads"),
            .init(command: .setDownloadsDirectory),
            .init(command: .setDeletesMachinesPermanently, isOn: false),
            .init(command: .setPrefersDXMT, isOn: true),
            .init(command: .setSSHInclude, isOn: true),
            .init(command: .refreshGraphics),
            .init(command: .installD3DMetal, location: "/Volumes/Toolkit"),
            .init(command: .removeD3DMetal),
            .init(command: .installRosetta, isOn: true),
        ]
        try checkFixture("ClientActions", requests)
    }
}
