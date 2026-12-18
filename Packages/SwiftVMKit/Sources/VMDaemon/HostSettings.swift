import Foundation
import Installers
import Observation
import SwiftVMProtocol
import VMCore

/// Settings shared by every machine in one data folder.
@MainActor @Observable
public final class HostSettings {
    private struct Values: Codable {
        var downloadsDirectory: String?
        var deletesMachinesPermanently: Bool?
        var prefersDXMT: Bool?

        enum CodingKeys: String, CodingKey {
            case downloadsDirectory, deletesMachinesPermanently
            case prefersDXMT = "windowsGraphics.prefersDXMT"
        }
    }

    private let file: URL
    private var values: Values
    let readError: VMErrorInfo?

    init(directory: URL, defaultsDomain: String?) throws {
        file = directory.appending(path: "settings.json")
        let saved: Values
        do {
            saved = try JSONDecoder().decode(Values.self, from: Data(contentsOf: file))
            readError = nil
        } catch CocoaError.fileReadNoSuchFile {
            saved = Values()
            readError = nil
        } catch is DecodingError {
            saved = Values()
            readError = VMErrorInfo(
                title: "Settings couldn't be read",
                message: "settings.json is damaged. SwiftVM will use your previous preferences or defaults until you change a setting."
            )
        } catch {
            throw VMError.invalidConfiguration("Couldn't read settings.json. \(error.localizedDescription)")
        }
        // Foundation rejects a suite named after the running app. In the app itself, the same
        // preferences are its standard defaults.
        let defaults = defaultsDomain.flatMap { domain in
            domain == Bundle.main.bundleIdentifier ? UserDefaults.standard : UserDefaults(suiteName: domain)
        }
        values = Values(
            downloadsDirectory: saved.downloadsDirectory ?? defaults?.string(forKey: Values.CodingKeys.downloadsDirectory.rawValue),
            deletesMachinesPermanently: saved.deletesMachinesPermanently ?? defaults?.bool(forKey: Values.CodingKeys.deletesMachinesPermanently.rawValue),
            prefersDXMT: saved.prefersDXMT ?? defaults?.bool(forKey: Values.CodingKeys.prefersDXMT.rawValue)
        )
    }

    var downloadsDirectory: URL {
        values.downloadsDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? ImageDownloader.defaultCacheDirectory
    }

    public var deletesMachinesPermanently: Bool { values.deletesMachinesPermanently ?? false }
    public var prefersDXMT: Bool { values.prefersDXMT ?? false }

    func setDownloadsDirectory(_ folder: URL?) throws {
        // Removing the key would bring back the folder in the app's preferences on the next launch.
        try save { $0.downloadsDirectory = (folder ?? ImageDownloader.defaultCacheDirectory).standardizedFileURL.path }
    }

    public func setDeletesMachinesPermanently(_ enabled: Bool) throws {
        try save { $0.deletesMachinesPermanently = enabled }
    }

    public func setPrefersDXMT(_ enabled: Bool) throws {
        try save { $0.prefersDXMT = enabled }
    }

    private func save(_ change: (inout Values) -> Void) throws {
        var updated = values
        change(&updated)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(updated).write(to: file, options: .atomic)
        values = updated
    }
}
