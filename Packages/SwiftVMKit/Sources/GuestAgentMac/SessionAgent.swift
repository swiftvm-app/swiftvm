import AppKit
import GuestChannel

/// A clipboard, as far as the agent has to do with one: what was copied last, as text.
protocol AgentPasteboard: AnyObject {
    /// Goes up whenever something is copied, by anyone.
    var changeCount: Int { get }
    /// What was copied, if it can be had as text.
    var text: String? { get }
    func setText(_ text: String)
}

/// The clipboard of the session the agent runs in.
final class SystemPasteboard: AgentPasteboard {
    private let pasteboard = NSPasteboard.general

    init() {}

    var changeCount: Int { pasteboard.changeCount }
    var text: String? { pasteboard.string(forType: .string) }

    func setText(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}

/// The half of the agent that runs in the session of whoever is logged in, where the clipboard is.
///
/// It tells the half that runs as root (``AgentDaemon``) when text is copied here, for the app on the
/// Mac, and puts on the clipboard what was copied there. It has no line to the Mac of its own.
///
/// It also does the jobs that take this session's screen, mouse or keyboard (``SessionJob``), when
/// the other half says there is one.
///
/// macOS has no way to be told that something was copied, so this looks at the clipboard's counter a
/// couple of times a second, which costs next to nothing, and only reads the clipboard when it has moved.
final class SessionAgent: @unchecked Sendable {
    private let pasteboard: any AgentPasteboard
    private let queue: DispatchQueue
    private let connect: () -> Int32?
    /// What jobs are done with. Without one, this half only shares the clipboard.
    private let desktop: (any AgentDesktop)?
    /// What begins drags of files from the Mac, on the main queue. Without one, this half takes none.
    private let drops: DropSource?
    private let connectForJob: @Sendable () -> Int32?
    private let lookInterval: TimeInterval
    private let retryInterval: TimeInterval
    private var daemon: AgentLine?
    /// The state of the clipboard that has been dealt with: told to the Mac, or put there from it.
    private var seenChangeCount: Int
    private var timer: (any DispatchSourceTimer)?

    /// - Parameters:
    ///   - queue: Where everything happens, the clipboard included.
    ///   - connect: Opens a line to the half that runs as root, or returns `nil` while it isn't there.
    ///   - connectForJob: Opens another one, for a job that half has announced.
    init(
        pasteboard: any AgentPasteboard, queue: DispatchQueue, desktop: (any AgentDesktop)? = nil, drops: DropSource? = nil,
        lookInterval: TimeInterval = 0.5,
        retryInterval: TimeInterval = 2,
        connect: @escaping () -> Int32? = { AgentSockets.connectToUnixSocket(path: AgentSockets.sessionSocketPath) },
        connectForJob: @escaping @Sendable () -> Int32? = { AgentSockets.connectToUnixSocket(path: AgentSockets.sessionJobSocketPath) }
    ) {
        self.pasteboard = pasteboard
        self.queue = queue
        self.desktop = desktop
        self.drops = drops
        self.connect = connect
        self.connectForJob = connectForJob
        self.lookInterval = lookInterval
        self.retryInterval = retryInterval
        // What is on the clipboard when the session begins was copied before anyone shared it.
        seenChangeCount = pasteboard.changeCount
    }

    /// Starts sharing. Safe to call from anywhere.
    func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            reachDaemon()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + lookInterval, repeating: lookInterval, leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in self?.lookAtClipboard() }
            timer.resume()
            self.timer = timer
        }
    }

    // MARK: Private

    /// Connects to the half that runs as root, and keeps trying while it isn't there: it is started
    /// with the system, this half with a login, and either can be replaced by a newer one at any time.
    private func reachDaemon() {
        guard daemon == nil else { return }
        guard let descriptor = connect() else {
            queue.asyncAfter(deadline: .now() + retryInterval) { [weak self] in self?.reachDaemon() }
            return
        }
        let line = AgentLine(descriptor: descriptor, queue: queue)
        daemon = line
        line.onLine = { [weak self] bytes in self?.handle(bytes) }
        line.onEnd = { [weak self, weak line] in
            guard let self, let line, daemon === line else { return }
            daemon = nil
            queue.asyncAfter(deadline: .now() + retryInterval) { [weak self] in self?.reachDaemon() }
        }
        line.start()
    }

    private func handle(_ bytes: Data) {
        if let notice = GuestMessageCoding.message(SessionJobNotice.self, from: bytes), notice.type == SessionJobNotice.kind {
            // A job takes as long as it takes. It has a thread of its own, and the clipboard goes on.
            if let desktop {
                Thread.detachNewThread { [connectForJob] in
                    SessionJob.run(token: notice.token, desktop: desktop, connect: connectForJob)
                }
            }
            return
        }
        switch GuestMessageCoding.message(HostMessage.self, from: bytes) {
        case .clipboard(let text):
            if pasteboard.text != text {
                pasteboard.setText(text)
            }
            // Putting it there moved the counter. That was this agent's doing, and is no news for the Mac.
            seenChangeCount = pasteboard.changeCount
        case .dropFiles(let id, let drop, let items):
            guard let drops else {
                answer(id, error: "Files can't be dropped in this session.")
                return
            }
            // It may wait for the drag before it to end. The clipboard goes on meanwhile.
            Task { @MainActor in
                let reason: String?
                do {
                    try await drops.ready(drop, items: items)
                    reason = nil
                } catch let failure as AgentFailure {
                    reason = failure.message
                } catch {
                    reason = error.localizedDescription
                }
                queue.async { self.answer(id, error: reason) }
            }
        case .cancelDrop(let id, let drop):
            if let drops {
                MainActor.assumeIsolated { drops.cancel(drop) }
            }
            answer(id, error: nil)
        default:
            break
        }
    }

    /// Answers a request that the other half passed on from the app.
    private func answer(_ id: Int, error: String?) {
        daemon?.send(GuestMessageCoding.line(for: AgentMessage.result(GuestRequestResult(id: id, ok: error == nil, error: error))))
    }

    private func lookAtClipboard() {
        let changeCount = pasteboard.changeCount
        guard changeCount != seenChangeCount else { return }
        seenChangeCount = changeCount
        // Text that is too long for a message, and what isn't text at all, stays here.
        guard let daemon, let text = pasteboard.text, !text.isEmpty,
              let line = GuestMessageCoding.clipboardLine(text, as: AgentMessage.clipboard(text:))
        else { return }
        daemon.send(line)
    }
}
