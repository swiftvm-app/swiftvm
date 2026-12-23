import SwiftVMProtocol
import Testing
@testable import SwiftVMCLI

@Suite struct RunnerArgumentsTests {
    @Test func everyRepositoryGetsTheSameSettings() throws {
        let options = ["--linux", "CI Linux", "--macos", "CI macOS", "--allow-forks", "--workflow", "ci.yml", "--workflow", ".github/workflows/release.yaml"]
        let settings = { (name: String) in
            RunnerRepository(
                name: name, templates: [GuestFamily.linux.rawValue: "CI Linux", GuestFamily.macOS.rawValue: "CI macOS"],
                allowsForks: true, workflows: [".github/workflows/ci.yml", ".github/workflows/release.yaml"]
            )
        }
        #expect(try Runner.parse(["serve", "owner/one"] + options + ["Owner/two"]) == .serve([settings("owner/one"), settings("Owner/two")]))
        #expect(try Runner.parse(["add"] + options + ["owner/one"]) == .add(settings("owner/one")))
        #expect(try Runner.parse(["add", "owner/one"]) == .add(RunnerRepository(name: "owner/one", templates: [:])))
        #expect(try Runner.parse(["remove", "owner/one"]) == .remove("owner/one"))
        #expect(try Runner.parse(["status"]) == .status)
        #expect(try Runner.parse(["image", "linux"]) == .image(RunnerImageRequest(system: "linux")))
        #expect(try Runner.parse(["image", "--replace", "macos"]) == .image(RunnerImageRequest(system: "macOS", replaces: true)))
        #expect(try Runner.parse(["image", "macos", "--xcode", "/Applications/Xcode.app"])
            == .image(RunnerImageRequest(system: "macOS", xcodePath: "/Applications/Xcode.app")))
        #expect(try Runner.parse(["image", "windows", "--build-tools"]) == .image(RunnerImageRequest(system: "windows", includesBuildTools: true)))
    }

    @Test(arguments: [
        [String](), ["serve"], ["list"], ["serve", "--linux", "t"],
        ["serve", "owner", "--linux", "t"], ["serve", "owner/repo/more", "--linux", "t"],
        ["serve", "../repo", "--linux", "t"], ["serve", "owner/repo?x", "--linux", "t"],
        ["serve", "https://github.com/owner/repo", "--linux", "t"],
        ["serve", "owner/repo", "OWNER/repo", "--linux", "t"],
        ["serve", "owner/repo", "--linux"], ["serve", "owner/repo", "--linux", "--allow-forks"],
        ["serve", "owner/repo", "--linux", "a", "--linux", "b"], ["serve", "owner/repo", "--linux", "t", "--public"],
        ["serve", "owner/repo", "--linux", "t", "--workflow", "../ci.yml"],
        ["add"], ["add", "owner/one", "owner/two"], ["remove"], ["remove", "owner/one", "--allow-forks"], ["status", "owner/one"],
        ["image"], ["image", "linux", "macos"], ["image", "ubuntu"], ["image", "macos", "--xcode"], ["image", "linux", "--xcode", "/Applications/Xcode.app"],
        ["image", "macos", "--build-tools"], ["image", "linux", "--allow-forks"],
    ])
    func whatIsUnclearIsRefused(arguments: [String]) {
        #expect(throws: Runner.ParseError.self) { try Runner.parse(arguments) }
    }
}
