import Foundation
import SwiftVMProtocol
import Testing

@Suite struct RunnerMessagesTests {
    @Test func onlyARepositorysNameIsTakenForOne() {
        for name in ["owner/repo", "some-org/My.repo_1"] {
            #expect(RunnerRepository.isValidName(name), "\(name)")
        }
        for name in [
            "", "repo", "/repo", "owner/", "owner/repo/", "owner/repo/actions", "https://github.com/owner/repo", "owner/..", "./repo",
            "owner/re po", "owner/repo?x", "owner/repo#x", "owner/%2e%2e", "owner/repo\n", "öwner/repo",
        ] {
            #expect(!RunnerRepository.isValidName(name), "\(name)")
        }
    }

    @Test func aWorkflowIsNamedByItsFileOrItsPath() {
        #expect(RunnerRepository.workflowPath("ci.yml") == ".github/workflows/ci.yml")
        #expect(RunnerRepository.workflowPath(".github/workflows/ci.yaml") == ".github/workflows/ci.yaml")
        for name in ["", "ci", ".yml", "../ci.yml", "workflows/ci.yml", "ci.yml@main", "CI build"] {
            #expect(RunnerRepository.workflowPath(name) == nil, "\(name)")
        }
    }

    @Test func aRepositorySavedWithoutChoicesRunsNoForks() throws {
        let saved = try JSONDecoder().decode(RunnerRepository.self, from: Data(#"{"name":"owner/repo","later":1}"#.utf8))
        #expect(saved == RunnerRepository(name: "owner/repo", templates: [:], allowsForks: false, workflows: []))
        let chosen = RunnerRepository(name: "owner/repo", templates: ["linux": "CI"], allowsForks: true, workflows: [".github/workflows/ci.yml"])
        #expect(try JSONDecoder().decode(RunnerRepository.self, from: JSONEncoder().encode(chosen)) == chosen)
    }
}
