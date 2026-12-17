import Foundation
import Testing
@testable import VMDaemon

@MainActor
@Suite struct HostSettingsTests {
    @Test func onlyMissingSettingsComeFromTheAppsPreferences() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "swiftvm-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(directory.path, forKey: "downloadsDirectory")
        defaults.set(true, forKey: "deletesMachinesPermanently")
        defaults.set(true, forKey: "windowsGraphics.prefersDXMT")
        let file = directory.appending(path: "settings.json")
        try Data(#"{"windowsGraphics.prefersDXMT":false}"#.utf8).write(to: file)

        let settings = try HostSettings(directory: directory, defaultsDomain: suite)
        #expect(settings.downloadsDirectory.path == directory.path)
        #expect(settings.deletesMachinesPermanently)
        #expect(!settings.prefersDXMT)

        try settings.setDeletesMachinesPermanently(false)
        try settings.setDownloadsDirectory(nil)
        let reloaded = try HostSettings(directory: directory, defaultsDomain: suite)
        #expect(!reloaded.deletesMachinesPermanently)
        #expect(reloaded.downloadsDirectory.path != directory.path)
        #expect(!reloaded.prefersDXMT)
        #expect(defaults.bool(forKey: "deletesMachinesPermanently"))
        #expect(defaults.string(forKey: "downloadsDirectory") == directory.path)
    }
}
