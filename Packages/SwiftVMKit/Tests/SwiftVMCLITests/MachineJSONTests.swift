import Foundation
import SwiftVMProtocol
import Testing
@testable import SwiftVMCLI

/// Scripts read these fields, so one that is renamed or lost here breaks them.
@Suite struct MachineJSONTests {
    @Test func aListingNamesItsFieldsAndUnits() throws {
        let machine = MachineSummary(
            id: UUID(uuidString: "6F0C1B52-3D0A-4E57-9C39-0B7E5C1D2A44")!, name: "Web/\"1\"", state: "running", system: "Ubuntu", family: "linux",
            address: "192.168.64.5", sshAlias: "web", cpuCount: 2, memorySize: 4 << 30, diskAllocated: 512, diskCapacity: 32 << 30,
            usage: MachineUsage(cpuPercent: 3.5, memoryBytes: 1024)
        )
        let creation = CreationSummary(name: "Box", system: "Linux", status: "Downloading", fraction: 0.5, error: nil)
        let response = ControlResponse(ok: true, machines: [machine], note: "Not part of it", creations: [creation])
        #expect(try MachineJSON.text(MachineJSON.Listing(response)) == """
        {"creations":[{"fraction":0.5,"name":"Box","status":"Downloading","system":"Linux"}],\
        "machines":[{"address":"192.168.64.5","cpuCount":2,"diskAllocated":512,"diskCapacity":34359738368,"family":"linux",\
        "id":"6F0C1B52-3D0A-4E57-9C39-0B7E5C1D2A44","memorySize":4294967296,"name":"Web/\\"1\\"","sshAlias":"web","state":"running",\
        "system":"Ubuntu","usage":{"cpuPercent":3.5,"memoryBytes":1024}}]}
        """)
    }

    @Test func theDetailsOfAMachineNameTheirFields() throws {
        let details = MachineDetails(
            location: "/tmp/Box.swiftvm", macAddress: "52:54:00:12:34:56", drives: [.init(path: "/tmp/a.iso", readOnly: true)],
            sharedFolders: [.init(name: "src", path: "/tmp/src", readOnly: false)],
            forwards: [.init(hostPort: 8080, guestPort: 80, udp: false, allowsOtherDevices: false, status: "listening")],
            snapshotCount: 1, guestTools: .init(version: "1.8", kernel: "6.17"), sharesClipboard: true,
            usbDevices: [USBDeviceSummary(id: 7, name: "Stick", identifier: "0781:5581", manufacturer: "Maker", serialNumber: "1", machine: "Box")],
            usbAutoConnect: ["Stick (0781:5581)"], setup: .init(name: "GNOME", state: "running", step: "Installing"),
            automation: .init(isAllowed: true, features: ["exec"]), locked: false, networkMode: "bridged", bridgedInterfaceIdentifier: "en0"
        )
        #expect(try MachineJSON.text(details) == """
        {"automation":{"features":["exec"],"isAllowed":true},"bridgedInterfaceIdentifier":"en0",\
        "drives":[{"path":"/tmp/a.iso","readOnly":true}],\
        "forwards":[{"allowsOtherDevices":false,"guestPort":80,"hostPort":8080,"status":"listening","udp":false}],\
        "guestTools":{"kernel":"6.17","version":"1.8"},"location":"/tmp/Box.swiftvm","locked":false,"macAddress":"52:54:00:12:34:56",\
        "networkMode":"bridged","setup":{"name":"GNOME","state":"running","step":"Installing"},\
        "sharedFolders":[{"name":"src","path":"/tmp/src","readOnly":false}],"sharesClipboard":true,"snapshotCount":1,\
        "usbAutoConnect":["Stick (0781:5581)"],\
        "usbDevices":[{"id":7,"identifier":"0781:5581","machine":"Box","manufacturer":"Maker","name":"Stick","serialNumber":"1"}]}
        """)
    }

    @Test func anOlderAppsAnswerKeepsBothArrays() throws {
        let response = try JSONDecoder().decode(ControlResponse.self, from: Data(#"{"ok":true,"machines":[]}"#.utf8))
        #expect(try MachineJSON.text(MachineJSON.Listing(response)) == #"{"creations":[],"machines":[]}"#)
    }

    @Test func aFailedWriteIsNotTakenForSuccess() throws {
        let unwritable = open("/dev/null", O_RDONLY)
        try #require(unwritable >= 0)
        defer { close(unwritable) }
        #expect(throws: ControlSocketError.system("write", EBADF)) { try MachineJSON.write(["Box"], to: unwritable) }
    }

    @Test func jsonComesLastOrIsRefused() {
        #expect(MachineJSON.isRequested(in: ["--json"], after: 0) == true)
        #expect(MachineJSON.isRequested(in: ["Box", "--json"], after: 1) == true)
        #expect(MachineJSON.isRequested(in: ["Box"], after: 1) == false)
        for arguments in [["--json"], ["--json", "Box"], ["Box", "--json", "--json"], ["Box", "extra", "--json"]] {
            #expect(MachineJSON.isRequested(in: arguments, after: 1) == nil)
        }
    }
}
