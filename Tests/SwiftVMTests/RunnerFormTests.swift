import SwiftVMProtocol
import Testing
@testable import SwiftVM

@Suite struct RunnerFormTests {
    @Test func aNewRepositoryNeedsATokenAndATemplateAndLeavesForksOut() throws {
        let configuration = VMConfiguration(name: "Box", os: GuestOS(family: .linux), cpuCount: 2, memorySize: 1 << 30, disks: [])
        var form = RunnerForm(templates: [VMTemplate(name: "Other", configuration: configuration), VMTemplate(name: "runner-linux", configuration: configuration)])
        form.name = " owner/repo "
        #expect(form.request == nil)
        form.token = "token\n"
        #expect(form.request == RunnerRequest(repositories: [RunnerRepository(name: "owner/repo", templates: ["linux": "runner-linux"])], token: "token"))
        form.templates[.linux] = nil
        #expect(form.request == nil)
        form.name = "repo"
        #expect(form.problem != nil)
    }

    @Test func editingKeepsTheTokenAndEverySetting() {
        let settings = RunnerRepository(
            name: "owner/repo", templates: ["linux": "CI", "macOS": "Mac"], allowsForks: true,
            workflows: [".github/workflows/ci.yml", ".github/workflows/release.yaml"]
        )
        var form = RunnerForm(editing: settings)
        #expect(form.request == RunnerRequest(repositories: [settings]))
        // A file that can't be one mustn't be dropped, which would leave all of them allowed.
        form.workflows = "../ci.yml"
        #expect(form.request == nil && form.problem != nil)
    }
}
