import SwiftVMProtocol
import Testing
@testable import SwiftVMCLI

@Suite struct RunnerArgumentsTests {
    @Test func everyRepositoryGetsTheSameSettings() throws {
        let parsed = try Runner.parse([
            "serve", "owner/one", "--linux", "CI Linux", "--macos", "CI macOS", "Owner/two", "--allow-forks",
            "--workflow", "ci.yml", "--workflow", ".github/workflows/release.yaml",
        ])
        #expect(parsed.map(\.name) == ["owner/one", "Owner/two"])
        for repository in parsed {
            #expect(repository.templates == [GuestFamily.linux.rawValue: "CI Linux", GuestFamily.macOS.rawValue: "CI macOS"])
            #expect(repository.allowsForks)
            #expect(repository.workflows == [".github/workflows/ci.yml", ".github/workflows/release.yaml"])
        }
        #expect(try Runner.parse(["serve", "owner/one", "--windows", "w"]).first?.allowsForks == false)
    }

    @Test(arguments: [
        [String](), ["serve"], ["list"], ["serve", "owner/repo"], ["serve", "--linux", "t"],
        ["serve", "owner", "--linux", "t"], ["serve", "owner/repo/more", "--linux", "t"],
        ["serve", "../repo", "--linux", "t"], ["serve", "owner/repo?x", "--linux", "t"],
        ["serve", "https://github.com/owner/repo", "--linux", "t"],
        ["serve", "owner/repo", "OWNER/repo", "--linux", "t"],
        ["serve", "owner/repo", "--linux"], ["serve", "owner/repo", "--linux", "--allow-forks"],
        ["serve", "owner/repo", "--linux", "a", "--linux", "b"], ["serve", "owner/repo", "--linux", "t", "--public"],
        ["serve", "owner/repo", "--linux", "t", "--workflow", "../ci.yml"],
    ])
    func whatIsUnclearIsRefused(arguments: [String]) {
        #expect(throws: Runner.ParseError.self) { try Runner.parse(arguments) }
    }
}
