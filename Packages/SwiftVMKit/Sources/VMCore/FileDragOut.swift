import Foundation
import GuestChannel
import SwiftVMProtocol

/// What a drag out of a guest needs of its machine. The machine itself, and a fake in tests.
@MainActor
protocol DragOutSource: AnyObject {
    /// The guest's system, which says how its paths are written.
    var family: GuestFamily { get }
    /// Has the guest watch the edges of its screen for a drag of files. `caught` is called once, with the
    /// paths of the files, if one comes over them. Throws why the guest can't watch.
    func catchDrag(caught: @escaping @MainActor ([String]) -> Void) async throws
    /// Copies the file or folder at `path` in the guest into `folder` on this Mac, and returns where it is.
    func copy(_ path: String, into folder: URL, onProgress: @escaping @Sendable (UInt64) -> Void) async throws -> URL
}

/// A drag in a guest that may leave the guest for this Mac, which then drags its files on.
///
/// As soon as the guest's button is held and moves, its agent puts up strips along the edges of its screen
/// that take drags, and says what a drag of files brings over them. The Mac's pointer leaving the guest
/// takes the guest's to an edge, so a drag that leaves is over a strip by then, and the Mac's own drag can
/// take over at once. The guest's button is let go of there, over what refuses the drop: the drag ends
/// with nothing moved. The app has each file copied out of the guest as its drag begins.
@MainActor
public final class FileDragOut {
    /// How long a copy that an app was given stays in the staging folder: long enough for the app to have
    /// read it.
    nonisolated static let keptFor: TimeInterval = 60 * 60
    /// The staging folder's folders that copies are being made into, or wait to be, which no sweep deletes
    /// however long they take.
    private static var filling: Set<URL> = []
    /// How many files are copied out of the guest at once: each is a job of its own in the guest, and a
    /// drag may drag hundreds.
    private static let together = 4

    private enum Stage {
        /// The guest watches for a drag of files.
        case watching
        /// A drag of files came to an edge of the guest's screen: the Mac may drag them on.
        case caught
        case over
    }

    private var stage = Stage.watching
    /// The files the guest's drag drags, by their paths and names, and where on this Mac each one's copy
    /// will be: the only ones this copies.
    public private(set) var items: [(path: String, name: String, copy: URL)] = []
    /// Each file's copy, made or being made: a file is copied once however often it is asked for.
    private var copies: [String: Task<URL, any Error>] = [:]
    /// How many copies are being made, and those waiting their turn, first first.
    private var copying = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    /// Whether the Mac's drag ended with nothing taking the files.
    public private(set) var isAbandoned = false
    /// Called as files are copied out of the guest, and with `nil` once all active copies end.
    public var onProgress: ((FileTransferProgress?) -> Void)?
    private var bytesByPath: [String: UInt64] = [:]
    private var completedCount = 0
    private var activeCopies = 0
    private let source: any DragOutSource
    private let input: (FileDrop.Input) -> Void
    private let staging: URL

    /// - Parameter input: Has the guest's pointer or left mouse button do something.
    public convenience init(machine: VirtualMachine, input: @escaping (FileDrop.Input) -> Void) {
        self.init(source: machine, input: input)
    }

    /// - Parameter staging: Where files dropped on the Mac are copied to first, a folder for each. By
    ///   default the app's folder in the temporary folder, which macOS empties when it restarts.
    init(
        source: any DragOutSource, input: @escaping (FileDrop.Input) -> Void,
        staging: URL = FileManager.default.temporaryDirectory.appending(path: "\(AppIdentity.current.bundleIdentifier).drag")
    ) {
        self.source = source
        self.input = input
        self.staging = staging
    }

    /// Has the guest watch for a drag of files. `caught` is called once a drag comes to an edge of the
    /// guest's screen before this is over: with its files, or with none when this Mac can't take what the
    /// guest named, and the drag stays the guest's. A guest that can't watch keeps its drags to itself.
    /// Returns whether the guest watches: without it, a drag leaving the guest is only a drag.
    @discardableResult
    public func start(caught: @escaping ([(path: String, name: String, copy: URL)]) -> Void) async -> Bool {
        do {
            try await source.catchDrag { [weak self] paths in
                guard let self, stage == .watching else { return }
                let items = place(paths)
                guard !items.isEmpty else {
                    stage = .over
                    return caught([])
                }
                self.items = items
                stage = .caught
                let staging = staging, filling = Self.filling
                Task.detached(priority: .utility) { Self.sweep(staging, keeping: filling) }
                caught(items)
            }
            return true
        } catch {
            // Nobody acts on why: the person is dragging, and the drag goes on in the guest as it would.
            return false
        }
    }

    /// The files at `paths`, each with the place of its copy, held by an empty file. None when the guest
    /// named something this Mac can't take, or the places can't be made.
    private func place(_ paths: [String]) -> [(path: String, name: String, copy: URL)] {
        // The guest's word: each is a file of its own, under a name that this Mac can give a file.
        let items = paths.compactMap { path in
            GuestFileCopy.place(of: path, on: source.family).map { place in
                (path: path, name: place.name, copy: staging.appending(path: UUID().uuidString).appending(path: place.name))
            }
        }
        guard !items.isEmpty, items.count == paths.count, Set(paths).count == paths.count else { return [] }
        // An app takes a file only if it is there as the Mac's drag begins, and reads it once it is
        // dropped: an empty file holds each copy's place until the copy takes it.
        do {
            for item in items {
                try FileManager.default.createDirectory(at: item.copy.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard FileManager.default.createFile(atPath: item.copy.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
            }
            return items
        } catch {
            for item in items { try? FileManager.default.removeItem(at: item.copy.deletingLastPathComponent()) }
            return []
        }
    }

    /// The Mac's drag has taken over, with the guest's pointer at `point` on an edge of its screen: the
    /// guest's button is let go of there, and its drag ends with nothing dropped.
    public func handOver(at point: CGPoint) {
        guard stage == .caught else { return }
        stage = .over
        // What is under the pointer is looked at anew as it moves, before the button is let go of: the
        // last move the guest saw may have been inside, over what takes the files.
        let input = input
        Task {
            input(.drag(point))
            try? await Task.sleep(for: FileDrop.pause)
            input(.release(point))
        }
    }

    /// The button was let go of without the Mac's drag taking over: the guest's drag ends as it would
    /// without this, and the places held for copies are let go of.
    public func cancel() {
        if stage == .caught {
            for item in items { try? FileManager.default.removeItem(at: item.copy.deletingLastPathComponent()) }
        }
        stage = .over
    }

    /// The Mac's drag ended with nothing taking the files: the copies still being made are called off, and
    /// all are deleted once they have stopped.
    public func abandon() {
        guard !isAbandoned else { return }
        isAbandoned = true
        onProgress?(nil)
        let copying = Array(copies.values)
        let folders = items.map { $0.copy.deletingLastPathComponent() }
        for copy in copying { copy.cancel() }
        Task {
            for copy in copying { _ = await copy.result }
            // They may be large.
            Task.detached(priority: .utility) {
                for folder in folders { try? FileManager.default.removeItem(at: folder) }
            }
        }
    }

    /// Copies the file or folder at `path`, one of ``items``, out of the guest to its place in a folder of
    /// its own in the staging folder, and returns that place. The caller moves it on and deletes the
    /// folder, or leaves it for an app that reads it there. A later drag's sweep deletes it then.
    public func copy(_ path: String) async throws -> URL {
        guard let item = items.first(where: { $0.path == path }) else { throw DropError("That isn't one of the files being dragged.") }
        if let copying = copies[path] { return try await copying.value }
        // Nothing took the files, and their places are gone.
        guard !isAbandoned else { throw CancellationError() }
        let folder = item.copy.deletingLastPathComponent()
        // No sweep deletes it while it waits its turn either.
        Self.filling.insert(folder)
        activeCopies += 1
        reportProgress()
        let copying = Task {
            defer {
                Self.filling.remove(folder)
                activeCopies -= 1
                reportProgress()
            }
            await turn()
            defer { done() }
            let placed = try await place(item.path, at: item.copy)
            completedCount += 1
            return placed
        }
        copies[path] = copying
        return try await copying.value
    }

    private func reportProgress() {
        guard !isAbandoned, activeCopies > 0 else {
            onProgress?(nil)
            return
        }
        let total = bytesByPath.values.reduce(0, +)
        onProgress?(FileTransferProgress(
            direction: .fromGuest, itemCount: items.count, completedItems: completedCount,
            itemName: items.count == 1 ? ShownText.line(items[0].name, limit: 200) : nil,
            bytesTransferred: total
        ))
    }

    /// Waits until fewer than ``together`` copies are being made.
    private func turn() async {
        guard copying >= Self.together else {
            copying += 1
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    /// A copy is made, or has failed: the next one waiting takes its turn.
    private func done() {
        if waiting.isEmpty {
            copying -= 1
        } else {
            waiting.removeFirst().resume()
        }
    }

    private func place(_ path: String, at place: URL) async throws -> URL {
        let folder = place.deletingLastPathComponent()
        // Apps were told where the copy would be as the drag began. It arrives beside that place, under a
        // name the guest can't give a file, and takes the place of what holds it in one step.
        let arriving = folder.appending(path: ".\(UUID().uuidString)", directoryHint: .isDirectory)
        do {
            // A copy called off while it waited its turn isn't made.
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: arriving, withIntermediateDirectories: true)
            let copied = try await source.copy(path, into: arriving) { [weak self] bytes in
                Task { @MainActor [weak self] in
                    guard let self, !self.isAbandoned, self.activeCopies > 0 else { return }
                    self.bytesByPath[path] = bytes
                    self.reportProgress()
                }
            }
            if rename(copied.path, place.path) != 0 {
                // A folder can't take a file's place in one step.
                try FileManager.default.removeItem(at: place)
                try FileManager.default.moveItem(at: copied, to: place)
            }
            try FileManager.default.removeItem(at: arriving)
            return place
        } catch {
            // What had arrived may be large.
            Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: folder) }
            throw error
        }
    }

    /// Deletes the folders in `staging` made more than ``keptFor`` ago, but for those in `keeping`. Runs
    /// once for each drag that drags files, off the main actor: the copies may be large.
    nonisolated static func sweep(_ staging: URL, keeping: Set<URL>, now: Date = Date()) {
        let folders = (try? FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: [.creationDateKey])) ?? []
        for folder in folders where !keeping.contains(where: { $0.standardizedFileURL == folder.standardizedFileURL }) {
            guard let made = try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate,
                  now.timeIntervalSince(made) > keptFor else { continue }
            try? FileManager.default.removeItem(at: folder)
        }
    }
}

extension VirtualMachine: DragOutSource {
    var family: GuestFamily { configuration.os.family }

    func catchDrag(caught: @escaping @MainActor ([String]) -> Void) async throws {
        // The files come out as a job, and it is checked for the same as one.
        guard configuration.automation.isAllowed else { throw GuestJobError.notAllowed(name: name) }
        guard state == .running, agent.isConnected else { throw GuestJobError.noAgent(name: name) }
        guard !agent.isLocked else { throw GuestJobError.locked(name: name) }
        guard agent.offers(GuestFeature.fileDragOut) else {
            throw GuestJobError.notOffered(name: name, version: agent.version.map { ShownText.line($0, limit: 32) })
        }
        guard let watching = await agent.catchDrag(caught: caught) else { throw GuestJobError.noAnswer(name: name) }
        try watching.get()
    }

    func copy(_ path: String, into folder: URL, onProgress: @escaping @Sendable (UInt64) -> Void) async throws -> URL {
        // A drag is a deliberate act: any size goes.
        guard let copied = try await copyOutOfGuest([path], into: folder, limit: .max, onProgress: onProgress).first else {
            throw DropError("“\(ShownText.line(path, limit: 200))” didn't come out of “\(name)”.")
        }
        // Any app can be given the copy, and reads what its links lead to. A folder may be large.
        try await Task.detached(priority: .userInitiated) { try GuestFileCopy.refuseLinksOut(of: copied) }.value
        return copied
    }
}
