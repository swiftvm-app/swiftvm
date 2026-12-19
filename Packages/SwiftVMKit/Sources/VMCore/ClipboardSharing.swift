import AppKit
import GuestChannel
import SwiftVMProtocol

/// A clipboard, as far as sharing it goes: what was copied last, as text or as files.
@MainActor
public protocol Clipboard: AnyObject {
    /// Goes up whenever something is copied, by anyone.
    var changeCount: Int { get }
    /// What was copied, if it can be had as text.
    var text: String? { get }
    /// What was copied, if it is files.
    var files: [URL]? { get }
    func setText(_ text: String)
    func setFiles(_ files: [URL])
}

/// This Mac's clipboard.
@MainActor
public final class SystemClipboard: Clipboard {
    private let pasteboard = NSPasteboard.general

    public init() {}

    public var changeCount: Int { pasteboard.changeCount }
    public var text: String? { pasteboard.string(forType: .string) }

    public var files: [URL]? {
        let files = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        return files?.isEmpty == false ? files : nil
    }

    public func setText(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    public func setFiles(_ files: [URL]) {
        pasteboard.clearContents()
        pasteboard.writeObjects(files.map { $0 as NSURL })
    }
}

/// Copies files between this Mac and a guest for the clipboard: by jobs in the guest, or a fake in tests.
@MainActor
protocol ClipboardFileCopier {
    /// Copies `files` into the guest's folder for the copy named `copy`.
    func copy(_ files: [URL], into machine: VirtualMachine, as copy: String) async throws
    /// Copies what is at `paths` in the guest into `folder`, and returns where each item is there. Gives
    /// up once more than `limit` bytes have come.
    func copy(_ paths: [String], outOf machine: VirtualMachine, into folder: URL, limit: Int) async throws -> [URL]
}

/// Copies them with jobs that the guest's agent runs.
struct GuestClipboardCopier: ClipboardFileCopier {
    func copy(_ files: [URL], into machine: VirtualMachine, as copy: String) async throws {
        try await machine.copyIntoGuestClipboard(files, copy: copy)
    }

    func copy(_ paths: [String], outOf machine: VirtualMachine, into folder: URL, limit: Int) async throws -> [URL] {
        try await machine.copyOutOfGuest(paths, into: folder, limit: limit)
    }
}

/// Keeps this Mac's clipboard and those of the guests that share theirs the same: text copied on the Mac
/// can be pasted in every such guest, and text copied in one of them on the Mac and in the others.
///
/// A guest takes part while its agent is connected and offers to share, and
/// its machine has clipboard sharing turned on. Text is shared as far as it fits in one of the agent's
/// messages. Files are shared with a guest whose agent offers it, as far as they come to
/// ``largestFileCopy``: they are copied over as soon as they are copied, and that side's clipboard has
/// them once they have all arrived. A guest that takes no files gets their names, as text, and files that
/// can't be copied from a guest come as their paths.
///
/// macOS has no way to be told that something was copied, so while there is a guest to tell, this checks
/// the clipboard's counter a couple of times a second. It reads the text only when a running guest
/// hasn't seen that change yet.
@MainActor
public final class ClipboardSharing {
    /// The most that files copied on one side may come to, in bytes, for them to be copied to the other.
    static let largestFileCopy = 1_000_000_000

    private let clipboard: any Clipboard
    /// Where the files copied in guests are kept on this Mac, a folder for each copy.
    private let staging: URL
    private let copier: any ClipboardFileCopier
    private let largestCopy: Int
    private let lookInterval: Duration
    private var guests: [UUID: VirtualMachine] = [:]
    private var watch: Task<Void, Never>?
    /// The Mac's last clipboard change dealt with for each guest. A counter, not the copied text:
    /// two copies of the same text are still separate changes.
    private var seenChangeCounts: [UUID: Int] = [:]
    /// The copies of files from this Mac on their way into each guest, and the Mac's clipboard change each
    /// is of. A guest has dealt with the change once its copy has arrived. Anything newer calls one off.
    private var deliveries: [UUID: (task: Task<Void, Never>, changeCount: Int, copy: String)] = [:]
    /// The time in the name of the last copy into a guest, in microseconds since 1970.
    private var lastCopyTime: UInt64 = 0
    /// The copy of files from a guest on its way to this Mac's clipboard, the guest, and the Mac's clipboard
    /// change it is to follow. Anything newer calls it off.
    private var fetch: (task: Task<Void, Never>, source: UUID, changeCount: Int)?

    /// - Parameter staging: Where to keep the files copied in guests, which this clears out as it goes. By
    ///   default the app's folder in the temporary folder, which macOS empties when it restarts, as it does
    ///   the clipboard. The next run clears out what the last left there.
    public convenience init(
        clipboard: any Clipboard = SystemClipboard(),
        staging: URL = FileManager.default.temporaryDirectory.appending(
            path: "\(AppIdentity.current.bundleIdentifier).clipboard", directoryHint: .isDirectory
        ),
        lookInterval: Duration = .milliseconds(500)
    ) {
        self.init(clipboard: clipboard, staging: staging, lookInterval: lookInterval, copier: GuestClipboardCopier())
    }

    init(
        clipboard: any Clipboard, staging: URL, lookInterval: Duration = .milliseconds(500), copier: any ClipboardFileCopier,
        largestCopy: Int = ClipboardSharing.largestFileCopy
    ) {
        self.clipboard = clipboard
        self.staging = staging
        self.copier = copier
        self.largestCopy = largestCopy
        self.lookInterval = lookInterval
    }

    /// Whether the Mac's clipboard is being watched, which it only is while a guest shares it.
    public var isWatching: Bool { watch != nil }

    /// Takes a machine in or out, as it is now. Call when its agent has connected or gone, and when its
    /// configuration has changed.
    public func update(_ machine: VirtualMachine) {
        let isEnabled = machine.configuration.clipboard.isShared
        if !isEnabled {
            // While sharing is off, the guest may copy something without telling the Mac.
            seenChangeCounts[machine.id] = nil
        }
        let shares = machine.agent.sharesClipboard && isEnabled
        guard shares != (guests[machine.id] != nil) else { return }
        guard shares else {
            guests[machine.id] = nil
            // A copy that didn't arrive is made again once the guest shares again.
            deliveries.removeValue(forKey: machine.id)?.task.cancel()
            if fetch?.source == machine.id {
                fetch?.task.cancel()
                fetch = nil
            }
            if guests.isEmpty {
                watch?.cancel()
                watch = nil
            }
            return
        }
        guests[machine.id] = machine
        // Keep the guest's place across reconnects: without a new copy on the Mac, the guest may
        // have something of its own to keep. A fresh login asks for the clipboard itself.
        look()
        if watch == nil {
            watch = Task { [weak self, lookInterval] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: lookInterval)
                    guard !Task.isCancelled else { return }
                    self?.look()
                }
            }
        }
    }

    /// Text was copied in a machine's guest.
    public func guest(_ machine: VirtualMachine, didCopy text: String) {
        guard guests[machine.id] != nil, !text.isEmpty else { return }
        // It is newer than files on their way, from that guest or to it.
        let changeCount = clipboard.changeCount
        let current = clipboard.text
        if !hasDealt(with: changeCount, in: machine), current != text, line(for: current) != nil || clipboard.files != nil {
            // A report on resume may come from before the pause. Give the guest the host copy it
            // hasn't seen yet, even if the watch hasn't noticed it either.
            look()
            return
        }
        fetch?.task.cancel()
        deliveries.removeValue(forKey: machine.id)?.task.cancel()
        if current != text {
            clipboard.setText(text)
        }
        // Putting it there moved the counter. The guest it came from has it already.
        let updatedCount = clipboard.changeCount
        seenChangeCounts[machine.id] = updatedCount
        let message = line(for: text)
        for (id, other) in guests where id != machine.id {
            send(message, at: updatedCount, to: other)
        }
    }

    /// Files were copied in a machine's guest, which are at `paths` there. They are copied to this Mac,
    /// whose clipboard has them once they are all here, unless something else has been copied meanwhile.
    public func guest(_ machine: VirtualMachine, didCopyFiles paths: [String]) {
        guard guests[machine.id] != nil, !paths.isEmpty else { return }
        let changeCount = clipboard.changeCount
        if !hasDealt(with: changeCount, in: machine) {
            // As with text, a report on resume may come from before the pause: the guest gets the Mac's copy
            // that it hasn't seen yet instead.
            look()
            if hasDealt(with: changeCount, in: machine) { return }
        }
        fetch?.task.cancel()
        deliveries.removeValue(forKey: machine.id)?.task.cancel()
        // What the guest copied takes the place of the Mac's copy there.
        seenChangeCounts[machine.id] = changeCount
        let folder = staging.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let task = Task { [weak self, copier, largestCopy] in
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let files = try await copier.copy(paths, outOf: machine, into: folder, limit: largestCopy)
                try Task.checkCancellation()
                // Something copied meanwhile, here or in a guest, is newer.
                guard let self, guests[machine.id] != nil, clipboard.changeCount == changeCount else { throw CancellationError() }
                clipboard.setFiles(files)
                // The guest they came from has them already. The others get them from the look.
                seenChangeCounts[machine.id] = clipboard.changeCount
                clearStaging(keeping: folder)
                look()
            } catch {
                // What didn't make it is of no use to anyone.
                Self.delete([folder])
                // Files that can't come, as too large a copy or with automation off, come as their paths
                // instead, unless something newer called them off. The guest keeps its files.
                guard !Task.isCancelled, let self, guests[machine.id] != nil, clipboard.changeCount == changeCount else { return }
                clipboard.setText(paths.joined(separator: "\n"))
                seenChangeCounts[machine.id] = clipboard.changeCount
                look()
            }
        }
        fetch = (task, machine.id, changeCount)
    }

    /// A machine's guest asks for what is on the Mac's clipboard: someone has logged in there, with a
    /// clipboard that has nothing from the Mac on it.
    public func guestWantsClipboard(_ machine: VirtualMachine) {
        guard guests[machine.id] != nil else { return }
        seenChangeCounts[machine.id] = nil
        look()
    }

    private func look() {
        let changeCount = clipboard.changeCount
        if let fetch, fetch.changeCount != changeCount {
            // Something was copied on the Mac since, which the files would take the place of.
            fetch.task.cancel()
            self.fetch = nil
        }
        let recipients = guests.values.filter { $0.state == .running && !hasDealt(with: changeCount, in: $0) }
        guard !recipients.isEmpty else { return }
        let files = clipboard.files
        let message = line(for: clipboard.text)
        for guest in recipients {
            if let files, guest.agent.sharesClipboardFiles {
                deliver(files, orText: message, at: changeCount, to: guest)
            } else {
                send(message, at: changeCount, to: guest)
            }
        }
    }

    /// Copies `files` into a guest, which then has them on its clipboard. Files that come to more than
    /// ``largestFileCopy``, or that can't be copied, go as the text the clipboard has instead, if any.
    private func deliver(_ files: [URL], orText line: Data?, at changeCount: Int, to machine: VirtualMachine) {
        deliveries.removeValue(forKey: machine.id)?.task.cancel()
        let copy = copyName()
        let task = Task { [weak self, copier, largestCopy] in
            var isDelivered = false
            do {
                // The guest's folder for the copy holds each item under its own name.
                let items = try FileDrop.items(files)
                // Nothing is copied that the message about it couldn't name.
                guard GuestMessageCoding.boundedLine(for: HostMessage.clipboardFiles(copy: copy, items: items)) != nil,
                      await Self.size(of: files, beyond: largestCopy) <= largestCopy
                else { throw CancellationError() }
                try await copier.copy(files, into: machine, as: copy)
                try Task.checkCancellation()
                // A copy made on the Mac meanwhile goes after this one, and takes its place.
                if self?.clipboard.changeCount == changeCount {
                    isDelivered = machine.agent.sendClipboardFiles(copy: copy, items: items)
                }
            } catch {
                // Something newer called it off, or it is shared as text after all.
            }
            guard !Task.isCancelled, let self else { return }
            if deliveries[machine.id]?.copy == copy {
                deliveries[machine.id] = nil
            }
            guard clipboard.changeCount == changeCount else { return }
            // What couldn't be written is sent again at the next look.
            if isDelivered || line.map({ machine.agent.sendClipboard(line: $0) }) ?? true {
                seenChangeCounts[machine.id] = changeCount
            }
        }
        deliveries[machine.id] = (task, changeCount, copy)
    }

    /// Whether a guest has dealt with the Mac's clipboard change, or has a copy of it on its way.
    private func hasDealt(with changeCount: Int, in machine: VirtualMachine) -> Bool {
        seenChangeCounts[machine.id] == changeCount || deliveries[machine.id]?.changeCount == changeCount
    }

    /// A name for a copy of files into a guest that sorts after those of the copies before it: the guest
    /// deletes older copies, but not one that is still arriving. Microseconds, then a UUID. The time goes
    /// on from the last copy's when the clock is set back.
    private func copyName() -> String {
        let now = UInt64(max(0, Date().timeIntervalSince1970 * 1_000_000))
        lastCopyTime = max(now, lastCopyTime + 1)
        return String(format: "%016llX-", lastCopyTime) + UUID().uuidString
    }

    /// How many bytes `files` come to, counted no further than past `limit`. The files are counted off
    /// the main actor, as there may be many.
    private nonisolated static func size(of files: [URL], beyond limit: Int) async -> Int {
        await Task.detached { count(files, beyond: limit) }.value
    }

    private nonisolated static func count(_ files: [URL], beyond limit: Int) -> Int {
        var total = 0
        for file in files {
            let values = try? file.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values?.isDirectory == true, values?.isSymbolicLink != true else {
                total += values?.fileSize ?? 0
                if total > limit { return total }
                continue
            }
            for case let inner as URL in FileManager.default.enumerator(at: file, includingPropertiesForKeys: [.fileSizeKey]) ?? .init() {
                total += (try? inner.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                if total > limit { return total }
            }
        }
        return total
    }

    /// Deletes the files that came from guests before, all but those in `folder`.
    private func clearStaging(keeping folder: URL) {
        let others = (try? FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)) ?? []
        Self.delete(others.filter { $0.standardizedFileURL != folder.standardizedFileURL })
    }

    /// Deletes `files` off the main actor: a copy may be large.
    private nonisolated static func delete(_ files: [URL]) {
        Task.detached(priority: .utility) {
            for file in files {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    private func line(for text: String?) -> Data? {
        guard let text, !text.isEmpty else { return nil }
        return GuestMessageCoding.clipboardLine(text, as: HostMessage.clipboard(text:))
    }

    private func send(_ line: Data?, at changeCount: Int, to machine: VirtualMachine) {
        // What is sent now is newer than files on their way.
        deliveries.removeValue(forKey: machine.id)?.task.cancel()
        // A paused guest can't read its connection. Anything queued on it is lost if the guest is
        // then suspended, so leave it to catch up to the current clipboard once it can read again.
        guard machine.state == .running else { return }
        if let line, !machine.agent.sendClipboard(line: line) { return }
        seenChangeCounts[machine.id] = changeCount
    }
}
