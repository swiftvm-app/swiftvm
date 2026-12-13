import AppKit
import GuestChannel

/// A clipboard, as far as sharing it goes: what was copied last, as text.
@MainActor
public protocol Clipboard: AnyObject {
    /// Goes up whenever something is copied, by anyone.
    var changeCount: Int { get }
    /// What was copied, if it can be had as text.
    var text: String? { get }
    func setText(_ text: String)
}

/// This Mac's clipboard.
@MainActor
public final class SystemClipboard: Clipboard {
    private let pasteboard = NSPasteboard.general

    public init() {}

    public var changeCount: Int { pasteboard.changeCount }
    public var text: String? { pasteboard.string(forType: .string) }

    public func setText(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}

/// Keeps this Mac's clipboard and those of the guests that share theirs the same: text copied on the Mac
/// can be pasted in every such guest, and text copied in one of them on the Mac and in the others.
///
/// A guest takes part while its agent is connected and offers to share, and
/// its machine has clipboard sharing turned on. Only text is shared, and only what fits in one of the
/// agent's messages.
///
/// macOS has no way to be told that something was copied, so while there is a guest to tell, this checks
/// the clipboard's counter a couple of times a second. It reads the text only when a running guest
/// hasn't seen that change yet.
@MainActor
public final class ClipboardSharing {
    private let clipboard: any Clipboard
    private let lookInterval: Duration
    private var guests: [UUID: VirtualMachine] = [:]
    private var watch: Task<Void, Never>?
    /// The Mac's last clipboard change dealt with for each guest. A counter, not the copied text:
    /// two copies of the same text are still separate changes.
    private var seenChangeCounts: [UUID: Int] = [:]

    public init(clipboard: any Clipboard = SystemClipboard(), lookInterval: Duration = .milliseconds(500)) {
        self.clipboard = clipboard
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
        let changeCount = clipboard.changeCount
        let current = clipboard.text
        if seenChangeCounts[machine.id] != changeCount, current != text, let message = line(for: current) {
            // A report on resume may come from before the pause. Give the guest the host copy it
            // hasn't seen yet, even if the watch hasn't noticed it either.
            send(message, at: changeCount, to: machine)
            return
        }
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

    /// A machine's guest asks for what is on the Mac's clipboard: someone has logged in there, with a
    /// clipboard that has nothing from the Mac on it.
    public func guestWantsClipboard(_ machine: VirtualMachine) {
        guard guests[machine.id] != nil else { return }
        seenChangeCounts[machine.id] = nil
        look()
    }

    private func look() {
        let changeCount = clipboard.changeCount
        let recipients = guests.values.filter { $0.state == .running && seenChangeCounts[$0.id] != changeCount }
        guard !recipients.isEmpty else { return }
        let message = line(for: clipboard.text)
        for guest in recipients {
            send(message, at: changeCount, to: guest)
        }
    }

    private func line(for text: String?) -> Data? {
        guard let text, !text.isEmpty else { return nil }
        return GuestMessageCoding.clipboardLine(text, as: HostMessage.clipboard(text:))
    }

    private func send(_ line: Data?, at changeCount: Int, to machine: VirtualMachine) {
        // A paused guest can't read its connection. Anything queued on it is lost if the guest is
        // then suspended, so leave it to catch up to the current clipboard once it can read again.
        guard machine.state == .running else { return }
        if let line, !machine.agent.sendClipboard(line: line) { return }
        seenChangeCounts[machine.id] = changeCount
    }
}
