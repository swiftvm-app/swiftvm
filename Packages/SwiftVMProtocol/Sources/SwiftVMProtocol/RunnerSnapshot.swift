import Foundation

/// The repositories that are served in the background, and how each of them is doing.
public struct RunnerSnapshot: Codable, Sendable, Equatable {
    public struct Repository: Codable, Sendable, Equatable, Identifiable {
        public var settings: RunnerRepository
        /// The jobs that have a copy.
        public var jobs: [Job]
        /// How many more jobs wait for one.
        public var queuedJobs: Int
        /// Why the next of those can't start yet, for each system that has one.
        public var waiting: [String]
        /// What is wrong, with how to fix it.
        public var problems: [String]
        /// The last job that a setting kept from running.
        public var heldBack: HeldBack?
        /// It was removed, and is here only until its last job is over.
        public var isRemoved: Bool

        public var id: String { settings.name }

        public init(
            settings: RunnerRepository, jobs: [Job] = [], queuedJobs: Int = 0, waiting: [String] = [], problems: [String] = [],
            heldBack: HeldBack? = nil, isRemoved: Bool = false
        ) {
            self.settings = settings
            self.jobs = jobs
            self.queuedJobs = queuedJobs
            self.waiting = waiting
            self.problems = problems
            self.heldBack = heldBack
            self.isRemoved = isRemoved
        }
    }

    public struct Job: Codable, Sendable, Equatable {
        public var name: String
        /// The machine it runs in, or that is being made for it.
        public var copy: String
        public var isRunning: Bool

        public init(name: String, copy: String, isRunning: Bool) {
            self.name = name
            self.copy = copy
            self.isRunning = isRunning
        }
    }

    public struct HeldBack: Codable, Sendable, Equatable {
        public var date: Date
        public var job: String
        public var reason: String
        /// The option of `swiftvm runner add` that would let it run, such as `--allow-forks`.
        public var option: String

        public init(date: Date = Date(), job: String, reason: String, option: String) {
            self.date = date
            self.job = job
            self.reason = reason
            self.option = option
        }
    }

    /// A template that is being built for GitHub jobs, or that couldn't be.
    public struct Image: Codable, Sendable, Equatable {
        /// A ``GuestFamily``, by its raw value.
        public var system: String
        /// The machine it is made in. While that is being created, its creation tells more.
        public var machine: String
        /// What is being done.
        public var step: String
        /// Why it came to nothing.
        public var problem: String?

        public init(system: String, machine: String, step: String, problem: String? = nil) {
            self.system = system
            self.machine = machine
            self.step = step
            self.problem = problem
        }
    }

    public var repositories: [Repository]
    /// One is gone once its template is there.
    public var images: [Image]
    /// Why the list of repositories couldn't be read.
    public var problem: String?

    public init(repositories: [Repository] = [], images: [Image] = [], problem: String? = nil) {
        self.repositories = repositories
        self.images = images
        self.problem = problem
    }
}
