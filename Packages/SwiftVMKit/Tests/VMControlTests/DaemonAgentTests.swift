import Foundation
import SwiftVMProtocol
import Testing
@testable import VMControl

@Suite struct DaemonAgentTests {
    @Test(arguments: ["/current", "/previous"])
    func startupRetriesOnceAfterTheOldDaemonExits(program: String) throws {
        var agent = DaemonAgent(identity: .development, program: "/current", environment: ["SWIFTVM_HOME": "/tmp/unused"])
        let plist = agent.directory.appending(path: "host.plist")
        let display = agent.displayService
        var running = true
        var actions: [String] = []
        agent.launchctl = { arguments in
            let command = try #require(arguments.first)
            if command == "print" {
                let pid = running ? "pid = 42" : ""
                return (true, "program = \(program)\n\"\(display)\" = {}\n\(pid)")
            }
            actions.append(command)
            return (command != "bootstrap" || actions.contains("bootout"), "")
        }

        var oldPID = try agent.start(plist: plist)
        try agent.retryStart(plist: plist, waitingFor: &oldPID)
        #expect(actions == ["bootstrap"])
        actions.removeAll()
        running = false
        try agent.retryStart(plist: plist, waitingFor: &oldPID)
        try agent.retryStart(plist: plist, waitingFor: &oldPID)
        let reload = program == agent.program ? [] : ["bootout", "bootstrap"]
        #expect(actions == ["bootstrap"] + reload + ["kickstart"])
    }

    @Test func onlyANewerToolCanStopTheDaemon() {
        for (newer, older) in [
            ("1.10.0", "1.9.9"), ("2.0.0-beta.1", "1.99.0"),
            ("1.2.3-beta.10", "1.2.3-beta.9"), ("1.2.3", "1.2.3-beta.10"),
        ] {
            let daemon = ProtocolHello(programVersion: older, features: ["quit"])
            #expect(DaemonAgent.upgrade(tool: newer, daemon: daemon, stopIfIdle: { true }) == .replace(waitForApp: false))
            #expect(DaemonAgent.upgrade(tool: newer, daemon: daemon, stopIfIdle: { false }) == .deferred)
            for tool in [newer, older, "development"] {
                let current = ProtocolHello(programVersion: newer, features: ["quit"])
                let decision = DaemonAgent.upgrade(tool: tool, daemon: current) {
                    Issue.record("Tool \(tool) tried to stop daemon \(newer).")
                    return true
                }
                #expect(decision == .keep)
            }
        }
    }

    @Test func anUpgradeWaitsForAnAppThatCouldOpenWindows() {
        let daemon = ProtocolHello(programVersion: "1.0.0", features: ["quit", "open"])
        #expect(DaemonAgent.upgrade(tool: "1.0.1", daemon: daemon, stopIfIdle: { true }) == .replace(waitForApp: true))
    }

    @Test func aCustomHomeGetsItsOwnJobAndLog() {
        let program = "/Applications/SwiftVM Dev Host.app/Contents/MacOS/swiftvm"
        let agent = DaemonAgent(identity: .development, program: program, environment: ["SWIFTVM_HOME": "/tmp/unused/../swiftvm test/"])
        let plist = agent.propertyList
        #expect(agent.label == "com.swiftvm.app.dev.host.home-2cb5be30")
        #expect(plist["Label"] as? String == agent.label)
        #expect(plist["EnvironmentVariables"] as? [String: String] == ["SWIFTVM_HOME": "/tmp/swiftvm test"])
        #expect(plist["ProgramArguments"] as? [String] == [program, "daemon"])
        #expect(plist["StandardOutPath"] as? String == "/tmp/swiftvm test/logs/daemon.log")
        #expect(plist["StandardErrorPath"] as? String == "/tmp/swiftvm test/logs/daemon.log")
        #expect(plist["LimitLoadToSessionType"] as? String == "Aqua")
        #expect(plist["ProcessType"] as? String == "Interactive")
        #expect(plist["ExitTimeOut"] as? Int == 60)
        #expect(plist["KeepAlive"] == nil && plist["RunAtLoad"] == nil)
        #expect(plist["MachServices"] as? [String: Bool] == ["com.swiftvm.app.dev.host.home-2cb5be30.display": true])
    }

    @Test func itStartsAtLoginOnlyWhileARepositoryIsServed() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var agent = DaemonAgent(identity: .development, program: "/tool", environment: ["SWIFTVM_HOME": directory.path])
        agent.agents = directory.appending(path: "LaunchAgents")
        func installed() throws -> NSDictionary { try NSDictionary(contentsOf: agent.install(), error: ()) }

        #expect(try installed()["RunAtLoad"] == nil && installed()["KeepAlive"] == nil)
        var runners = RunnerSettings()
        runners.set(RunnerRepository(name: "owner/repo", templates: ["linux": "CI"]))
        try runners.save(in: directory)
        #expect(try installed()["RunAtLoad"] as? Bool == true)
        #expect(try installed()["KeepAlive"] as? [String: Bool] == ["Crashed": true])
        #expect(try installed()["ProgramArguments"] as? [String] == ["/tool", "daemon"])

        runners.remove("owner/repo")
        try runners.save(in: directory)
        #expect(try installed()["RunAtLoad"] == nil && installed()["KeepAlive"] == nil)
    }

    @Test func theTwoAppsHaveSeparateJobsWithoutAnOverride() {
        let app = DaemonAgent(identity: .release, program: "/tool", environment: [:])
        let dev = DaemonAgent(identity: .development, program: "/tool", environment: ["SWIFTVM_HOME": ""])
        #expect(app.label == "com.swiftvm.app.host")
        #expect(dev.label == "com.swiftvm.app.dev.host")
        #expect(app.propertyList["EnvironmentVariables"] == nil)
        #expect(dev.propertyList["EnvironmentVariables"] == nil)
    }
}
