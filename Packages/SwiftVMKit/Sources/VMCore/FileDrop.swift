import Foundation
import GuestChannel
import SwiftVMProtocol

/// What a drop needs of its machine. The machine itself, and a fake in tests.
@MainActor
protocol DropTarget: AnyObject {
    /// Has the guest ready its drag of `items`, which are about to arrive in the drop's folder. Throws why
    /// it won't.
    func readyDrop(_ drop: String, items: [DroppedItem]) async throws
    /// Copies `files` into the drop's folder in the guest. Throws why they didn't all arrive. Calling it
    /// off stops the copy.
    func copy(_ files: [URL], into drop: String, onProgress: @escaping @Sendable (UInt64) -> Void) async throws
    /// Has the guest call off its drag, and delete what arrived for it. Returns once it has, or hasn't
    /// answered in time.
    func cancelDrop(_ drop: String) async
}

/// Files dragged from this Mac onto a machine's screen, on their way into the guest.
///
/// The guest's own drag drops them, so that they land wherever they are let go, in whatever is there, as
/// from a drag that began in the guest. The guest's agent readies that drag and puts up something over
/// the screen for it to begin on. This presses the guest's mouse button there, moves the pointer with the
/// Mac's while the files are copied into the guest, and lets go only once they are all there: whatever
/// takes them finds them whole. A drag that is called off is called off by the agent, which sees that
/// what the button is let go of over takes nothing: Escape would go to whichever app has the keyboard.
@MainActor
public final class FileDrop {
    /// What the drop has the guest's pointer and left mouse button do, at points of its screen in pixels.
    public enum Input: Equatable, Sendable {
        case move(CGPoint)
        case press(CGPoint)
        case drag(CGPoint)
        case release(CGPoint)
    }

    /// Whether the guest's pointer is the drop's. Until the drop is over, the Mac's own pointer doesn't
    /// reach the guest: it would let go of the drag.
    public var holdsPointer: Bool { stage != .over }
    /// Called when the guest won't take the files, with why.
    public var onRefusal: ((String) -> Void)?
    /// Called when files that were let go of didn't get to the guest, with why, for the person to see. Files
    /// that the guest wouldn't take say why when they are let go of as well.
    public var onFailure: ((String) -> Void)?
    /// Called as files are copied into the guest, and with `nil` once the copy ends.
    public var onProgress: ((FileTransferProgress?) -> Void)?

    /// How long a guest is given to see one thing that the pointer does before the next.
    static let pause: Duration = .milliseconds(25)

    private enum Stage {
        /// The guest is readying its drag.
        case readying
        /// The guest's mouse button is down, and the drag is the pointer's.
        case held
        /// Let go of on the Mac, and waiting for the files to arrive before the guest lets go too.
        case dropping
        /// Called off, and waiting for the guest to call its drag off before it lets go, if it was pressed.
        case cancelling
        case over
    }

    private var stage = Stage.readying {
        didSet {
            guard stage == .over else { return }
            for waiting in ending { waiting.resume() }
            ending = []
        }
    }
    /// Who waits for the drop to be over.
    private var ending: [CheckedContinuation<Void, Never>] = []
    /// Why the guest wouldn't take the files.
    private var refusal: String?
    /// Where the Mac's pointer is, in the guest's pixels.
    private var point: CGPoint
    private var isDropped = false
    private let files: [URL]
    /// The drop's name in the guest, which its folder there has.
    private let name = UUID().uuidString.lowercased()
    private let target: any DropTarget
    private let input: (Input) -> Void
    private var copy: Task<Void, any Error>?
    private var sizing: Task<Void, Never>?
    private var isCopying = false
    private var bytesTransferred: UInt64 = 0
    private var totalBytes: UInt64?

    /// - Parameters:
    ///   - files: Files and folders on this Mac.
    ///   - point: Where the drag came onto the guest's screen, in its pixels.
    ///   - input: Has the guest's pointer or left mouse button do something.
    public convenience init(files: [URL], at point: CGPoint, machine: VirtualMachine, input: @escaping (Input) -> Void) {
        self.init(files: files, at: point, target: machine, input: input)
    }

    init(files: [URL], at point: CGPoint, target: any DropTarget, input: @escaping (Input) -> Void) {
        self.files = files
        self.point = point
        self.target = target
        self.input = input
    }

    /// Has the guest ready its drag, once `previous` is over: both press the same button. Until then, the
    /// drop isn't over either, even when it is called off.
    public func start(after previous: FileDrop? = nil) {
        Task {
            await previous?.over()
            await ready()
        }
    }

    /// Returns once the drop is over, and the guest's pointer is free.
    public func over() async {
        guard stage != .over else { return }
        await withCheckedContinuation { ending.append($0) }
    }

    /// The Mac's pointer moved while dragging the files over the guest's screen.
    public func move(to point: CGPoint) {
        guard stage == .readying || stage == .held else { return }
        self.point = point
        if stage == .held {
            input(.drag(point))
        }
    }

    /// The files were let go of at this point of the guest's screen.
    public func drop(at point: CGPoint) {
        if let refusal, !isDropped {
            isDropped = true
            onFailure?(refusal)
            return
        }
        guard !isDropped, stage == .readying || stage == .held else { return }
        move(to: point)
        isDropped = true
        if stage == .held {
            finish()
        }
    }

    /// The drag left the guest's screen, or ended elsewhere: the files go nowhere.
    public func cancel() {
        switch stage {
        case .readying:
            // Over once the guest has answered, and called its drag off: the next drop's comes after it.
            stage = .cancelling
        case .held:
            copy?.cancel()
            finishProgress()
            callOff()
        case .dropping, .cancelling, .over:
            break
        }
    }

    // MARK: Private

    private func ready() async {
        // Called off while the drop before it was still under way, and the guest was never asked.
        guard stage == .readying else {
            stage = .over
            return
        }
        do {
            try await target.readyDrop(name, items: Self.items(files))
        } catch {
            refuse(error.localizedDescription)
            return
        }
        if stage == .readying {
            // A guest takes a press for one on what was under the pointer before, if the pointer hasn't
            // moved since the panel came up there. It arrives from a little way off, as a hand does.
            await perform([.move(aside(point)), .move(point)])
            try? await Task.sleep(for: Self.pause)
        }
        guard stage == .readying else {
            // Nothing was pressed yet, and nothing is let go of.
            await target.cancelDrop(name)
            stage = .over
            return
        }
        isCopying = true
        reportProgress()
        let filesToSize = files
        sizing = Task { [weak self] in
            let estimate = Task.detached(priority: .utility) {
                GuestFileCopy.estimatedArchiveSize(of: filesToSize)
            }
            let size = await withTaskCancellationHandler {
                await estimate.value
            } onCancel: {
                estimate.cancel()
            }
            guard let self, let size, self.isCopying else { return }
            self.totalBytes = size
            self.reportProgress()
        }
        copy = Task { [weak self, target, files, name] in
            defer { self?.finishProgress() }
            try await target.copy(files, into: name) { [weak self] bytes in
                Task { @MainActor in
                    guard let self, self.isCopying else { return }
                    self.bytesTransferred = bytes
                    self.reportProgress()
                }
            }
        }
        stage = .held
        input(.press(point))
        if isDropped {
            finish()
        }
    }

    private func finish() {
        stage = .dropping
        Task {
            do {
                try await copy?.value
                input(.release(point))
                stage = .over
            } catch {
                callOff(failure: error.localizedDescription)
            }
        }
    }

    /// Has the guest call off its drag, and then lets go of the button.
    private func callOff(failure: String? = nil) {
        stage = .cancelling
        Task {
            await target.cancelDrop(name)
            // What is under the pointer is looked at anew as it moves, before the button is let go of.
            await perform([.drag(aside(point)), .drag(point), .release(point)])
            stage = .over
            if let failure {
                onFailure?(failure)
            }
        }
    }

    /// Has the guest's pointer do each of `steps` in turn, giving the guest time to see each.
    private func perform(_ steps: [Input]) async {
        for (index, step) in steps.enumerated() {
            if index > 0 { try? await Task.sleep(for: Self.pause) }
            input(step)
        }
    }

    private func aside(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x >= 2 ? point.x - 2 : point.x + 2, y: point.y)
    }

    private func reportProgress() {
        guard isCopying else { return }
        onProgress?(FileTransferProgress(
            direction: .toGuest, itemCount: files.count,
            itemName: files.count == 1 ? GuestFileCopy.name(of: files[0]) : nil,
            bytesTransferred: bytesTransferred, totalBytes: totalBytes
        ))
    }

    private func finishProgress() {
        sizing?.cancel()
        sizing = nil
        guard isCopying else { return }
        isCopying = false
        onProgress?(nil)
    }

    private func refuse(_ reason: String) {
        let wasDropped = isDropped
        refusal = reason
        stage = .over
        onRefusal?(reason)
        if wasDropped {
            onFailure?(reason)
        }
    }

    /// The items as the guest is told of them: each by its name, and whether it is a folder. A link is
    /// copied as the link itself.
    static func items(_ files: [URL]) throws -> [DroppedItem] {
        var names = Set<String>()
        return try files.map { file in
            var information = stat()
            guard file.isFileURL, lstat(file.path, &information) == 0 else {
                throw DropError("“\(file.lastPathComponent)” isn't there any more.")
            }
            let name = GuestFileCopy.name(of: file)
            // Both would land in one place in the guest, and one would take the other's.
            guard names.insert(name).inserted else { throw DropError("Two of the items are named “\(name)”.") }
            return DroppedItem(name: name, isFolder: information.st_mode & S_IFMT == S_IFDIR)
        }
    }
}

/// Why files dragged onto a guest's screen can't be dropped there.
struct DropError: Error, LocalizedError {
    var message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}

extension VirtualMachine: DropTarget {
    func readyDrop(_ drop: String, items: [DroppedItem]) async throws {
        // The files arrive as a job, and it is checked for the same as one.
        guard configuration.automation.isAllowed else { throw GuestJobError.notAllowed(name: name) }
        guard state == .running, agent.isConnected else { throw GuestJobError.noAgent(name: name) }
        guard !agent.isLocked else { throw GuestJobError.locked(name: name) }
        guard agent.offers(GuestFeature.fileDrop) else {
            throw GuestJobError.notOffered(name: name, version: agent.version.map { ShownText.line($0, limit: 32) })
        }
        // The items are named in one line, and an agent passes over a line that is longer than lines may be.
        guard GuestMessageCoding.line(for: HostMessage.dropFiles(id: .max, drop: drop, items: items)).count < GuestProtocol.maximumLineLength else {
            throw DropError("That's more than can be dropped at once. Put the items in a folder, and drop that.")
        }
        guard let answer = await agent.readyDrop(drop, items: items) else { throw GuestJobError.noAnswer(name: name) }
        guard answer.ok else {
            // The guest's own words, made fit to show on this Mac.
            let reason = answer.error.map { ShownText.line($0, limit: GuestJobError.longestReason) } ?? ""
            throw GuestJobError.refused(reason.isEmpty ? "The guest tools in “\(name)” refused, without saying why." : reason)
        }
    }

    func copy(_ files: [URL], into drop: String, onProgress: @escaping @Sendable (UInt64) -> Void) async throws {
        let folder = switch configuration.os.family {
        case .macOS: GuestDropFolder.macOS + "/" + drop
        case .linux: GuestDropFolder.linux + "/" + drop
        case .windows: GuestDropFolder.windows + #"\"# + drop
        }
        try await copyIntoGuest(files, folder: folder, onProgress: onProgress)
    }

    func cancelDrop(_ drop: String) async {
        await agent.cancelDrop(drop)
    }
}
