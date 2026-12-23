import Foundation
import SwiftVMProtocol

/// The repositories whose GitHub jobs run in the background, as `runners.json` in the data folder has
/// them. It has no token: those are in the keychain.
package struct RunnerSettings: Codable, Equatable {
    package private(set) var repositories: [RunnerRepository] = []

    package init() {}

    /// The list in `directory`, which is empty as long as nothing was ever added.
    package init(directory: URL) throws {
        let saved: Self
        do {
            saved = try JSONDecoder().decode(Self.self, from: Data(contentsOf: Self.file(in: directory)))
        } catch CocoaError.fileReadNoSuchFile {
            return
        }
        // Someone may have written it by hand. A name becomes part of a web address, and two loops for
        // one repository would take each other's jobs.
        for repository in saved.repositories {
            guard RunnerRepository.isValidName(repository.name), self.repository(named: repository.name) == nil else {
                throw CocoaError(.fileReadCorruptFile)
            }
            repositories.append(repository)
        }
    }

    package func repository(named name: String) -> RunnerRepository? {
        repositories.first { $0.isNamed(name) }
    }

    /// Adds a repository, or gives the one of that name these settings.
    package mutating func set(_ repository: RunnerRepository) {
        if let index = repositories.firstIndex(where: { $0.isNamed(repository.name) }) {
            repositories[index] = repository
        } else {
            repositories.append(repository)
        }
    }

    package mutating func remove(_ name: String) {
        repositories.removeAll { $0.isNamed(name) }
    }

    package func save(in directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(self).write(to: Self.file(in: directory), options: .atomic)
    }

    private static func file(in directory: URL) -> URL { directory.appending(path: "runners.json") }
}
