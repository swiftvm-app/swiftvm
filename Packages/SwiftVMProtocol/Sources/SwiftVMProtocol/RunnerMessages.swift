import Foundation

/// A repository on github.com whose Actions jobs run on this Mac, with what the person chose for it.
public struct RunnerRepository: Codable, Sendable, Hashable {
    /// `owner/name`.
    public var name: String
    /// The template that each system's jobs run in, by name or UUID, under the raw value of its
    /// ``GuestFamily``. A system without one runs no jobs.
    public var templates: [String: String]
    /// Whether jobs from forks run too and, in a repository that others can see, jobs from events that
    /// outsiders can cause.
    public var allowsForks: Bool
    /// The workflow files whose jobs run, by their path in the repository. Empty for all of them.
    public var workflows: [String]

    public init(name: String, templates: [String: String], allowsForks: Bool = false, workflows: [String] = []) {
        self.name = name
        self.templates = templates
        self.allowsForks = allowsForks
        self.workflows = workflows
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        templates = try container.decodeIfPresent([String: String].self, forKey: .templates) ?? [:]
        allowsForks = try container.decodeIfPresent(Bool.self, forKey: .allowsForks) ?? false
        workflows = try container.decodeIfPresent([String].self, forKey: .workflows) ?? []
    }

    /// GitHub doesn't tell upper from lower case in a repository's name.
    public func isNamed(_ name: String) -> Bool { self.name.lowercased() == name.lowercased() }

    /// What a job asks for with `runs-on` to run here, for each system that has a template.
    public var labels: [String] {
        GuestFamily.allCases.filter { templates[$0.rawValue] != nil }.map { "swiftvm-\($0.rawValue.lowercased())" }
    }

    /// Whether `name` can be a repository's on GitHub. It becomes part of a web address, so nothing else
    /// may pass.
    public static func isValidName(_ name: String) -> Bool {
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy { part in
            (1...100).contains(part.count) && part != "." && part != ".."
                && part.utf8.allSatisfy { byte in
                    let character = Character(UnicodeScalar(byte))
                    return character.isASCII && (character.isLetter || character.isNumber || "-_.".contains(character))
                }
        }
    }

    /// The path in a repository of the workflow file that someone named as `ci.yml` or by its whole path,
    /// or `nil` if no workflow file can be called that. GitHub reads them from one folder only.
    public static func workflowPath(_ text: String) -> String? {
        let folder = ".github/workflows/"
        let file = text.hasPrefix(folder) ? String(text.dropFirst(folder.count)) : text
        let isPlain = !file.contains("/") && !file.contains("@") && !file.unicodeScalars.contains { $0.properties.generalCategory == .control }
        guard isPlain, file.count > 4, file.hasSuffix(".yml") || file.hasSuffix(".yaml") else { return nil }
        return folder + file
    }
}

/// What `serve-runners`, `add-runner` and `remove-runner` ask for. The last two are about one repository.
public struct RunnerRequest: Codable, Sendable, Equatable {
    public var repositories: [RunnerRepository]
    /// What to sign in to GitHub with. The daemon keeps it in memory for `serve-runners`, and in the
    /// keychain for `add-runner`, which without one goes on with the token it has for the repository.
    public var token: String?
    /// For `make-runner-image`, which is about no repository.
    public var image: RunnerImageRequest?

    public init(repositories: [RunnerRepository], token: String? = nil, image: RunnerImageRequest? = nil) {
        self.repositories = repositories
        self.token = token
        self.image = image
    }
}

/// A template to build for GitHub jobs: `runner-linux` and so on.
public struct RunnerImageRequest: Codable, Sendable, Equatable {
    /// A ``GuestFamily``, by its raw value.
    public var system: String
    /// Build a new one although there is one. The old one goes once the new one is there.
    public var replaces: Bool?
    /// For macOS: absolute path of the Xcode on this Mac to copy into it. Without one it has Apple's
    /// Command Line Tools.
    public var xcodePath: String?
    /// For Windows: add Visual Studio Build Tools. Whoever sets this accepts their licence.
    public var includesBuildTools: Bool?

    public init(system: String, replaces: Bool? = nil, xcodePath: String? = nil, includesBuildTools: Bool? = nil) {
        self.system = system
        self.replaces = replaces
        self.xcodePath = xcodePath
        self.includesBuildTools = includesBuildTools
    }
}

/// A line of the stream that `serve-runners` opens, from the daemon.
public struct RunnerEvent: Codable, Sendable, Equatable {
    public var date: Date
    public var message: String
    /// Something isn't as it should be.
    public var isProblem: Bool?
    /// On the last line: the status for the tool to exit with.
    public var ended: Int32?

    public init(date: Date = Date(), message: String, isProblem: Bool? = nil, ended: Int32? = nil) {
        self.date = date
        self.message = message
        self.isProblem = isProblem
        self.ended = ended
    }
}

/// A line of that stream from the tool.
public struct RunnerInstruction: Codable, Sendable, Equatable {
    /// Take no new jobs, and end once the running ones have. Hanging up ends those too.
    public var finish: Bool?

    public init(finish: Bool? = nil) {
        self.finish = finish
    }
}
