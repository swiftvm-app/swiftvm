import Foundation
import SwiftVMProtocol
import Testing
import VMCore
@testable import SSHIntegration
@testable import VMDaemon
@testable import VZEngine

@MainActor
@Suite struct NewMachineSettingsTests {
    @Test(arguments: ["root", "Jane.Doe", "123", ""])
    func macAccountStartsWithAUsableNameWhenTheHostNameIsNotUsable(hostName: String) {
        let user = MachineHost.suggestedUserName(for: .macOS, from: hostName)
        #expect(GuestProvisioning.problem(withUserName: user) == nil)
    }

    @Test func aDownloadedMacImageCannotSilentlyDropAnExplicitKey() throws {
        let account = GuestProvisioning(fullName: "Test User", userName: "username", password: "password")
        let request = MacInstallRequest(
            name: "Mac", image: nil, cpuCount: 4, memorySize: 8 << 30, diskCapacity: 64 << 30,
            account: account, installsSSHKey: true,
            selectedSSHKey: .init(publicKey: "fixture", privateKeyPath: "/tmp/key"), location: nil
        )
        var image = MacRestoreImage(
            url: URL(fileURLWithPath: "/tmp/install.ipsw"), majorVersion: 26, minorVersion: 0,
            patchVersion: 0, buildVersion: "test", requirements: nil
        )
        #expect(throws: VMError.self) { try request.account(for: image) }
        image.majorVersion = 27
        #expect(try request.account(for: image) == account)
    }
}
