import AppKit
import GuestChannel
import SwiftVMProtocol
import Synchronization

/// The latest complete picture and cursor belong to the run. Opening a viewer needs
/// neither a second connection to QEMU nor another draw from an idle guest.
@MainActor
package final class QEMUDisplaySource {
    private let input: any GuestScreenInput
    private let redraw: Redraw
    private let viewers = NSHashTable<QEMUDisplay>.weakObjects()
    private let resize: (DisplayPixels) -> Void
    private var picture: RFBClient.Picture?
    private var cursor: GuestCursor?
    private var pointer: GuestCursor?
    private var scale: Double

    init(input: any GuestScreenInput, scale: Double, redraw: Redraw, resize: @escaping (DisplayPixels) -> Void) {
        self.input = input
        self.redraw = redraw
        self.scale = scale
        self.resize = resize
        redraw.deliver = { [weak self] in self?.sendNext() }
    }

    package func attach(
        frame: @escaping (RFBClient.Picture, Double, CGRect?, String) -> Void,
        cursor: @escaping (GuestCursor?) -> Void
    ) -> QEMUDisplay {
        sendNext()
        let display = QEMUDisplay(source: self, controls: ScreenControls(input), frame: frame, cursor: cursor)
        viewers.add(display)
        replay(to: display)
        cursor(pointer ?? self.cursor)
        return display
    }

    // Viewers share one sent slot. The reader can then always replace the pending
    // picture with its next completed write, even if the main queue falls behind.
    fileprivate func sendNext() {
        let active = viewers.allObjects
        guard !active.contains(where: \.reading), let (picture, damage) = redraw.take() else { return }
        self.picture = picture
        for viewer in active { viewer.show(picture, scale: scale, damage: damage) }
    }

    func show(cursor: GuestCursor?) {
        self.cursor = cursor
        if pointer == nil { viewers.allObjects.forEach { $0.cursor(cursor) } }
    }

    func show(pointer: GuestCursor?) {
        self.pointer = pointer
        viewers.allObjects.forEach { $0.cursor(pointer ?? cursor) }
    }

    fileprivate var vnc: RFBClient? { input as? RFBClient }

    fileprivate func fit(_ size: DisplayPixels) {
        scale = size.scale
        resize(size)
    }

    @discardableResult
    fileprivate func refreshBackdrop() -> Bool {
        guard let vnc else { return false }
        let clear = viewers.allObjects.contains(where: \.hasRegions)
        guard vnc.clearsBackdrop != clear else { return false }
        vnc.clearsBackdrop = clear
        return true
    }

    fileprivate var reporting: Bool { viewers.allObjects.contains(where: \.reportsWindows) }

    fileprivate func replay(to viewer: QEMUDisplay) {
        if let picture { viewer.show(picture, scale: scale, damage: nil) }
    }

    fileprivate func remove(_ display: QEMUDisplay) {
        viewers.remove(display)
        if display.hasRegions { refreshBackdrop() }
        if display.reading { sendNext() }
    }
}

@MainActor
package final class QEMUDisplay {
    private let source: QEMUDisplaySource
    package let controls: ScreenControls
    private let frame: (RFBClient.Picture, Double, CGRect?, String) -> Void
    fileprivate let cursor: (GuestCursor?) -> Void
    private var resizeRequest: Task<Void, Never>?
    fileprivate var reading = false
    private var needsReplay = false
    fileprivate var hasRegions = false
    fileprivate var reportsWindows = false

    fileprivate init(
        source: QEMUDisplaySource, controls: ScreenControls,
        frame: @escaping (RFBClient.Picture, Double, CGRect?, String) -> Void,
        cursor: @escaping (GuestCursor?) -> Void
    ) {
        self.source = source
        self.controls = controls
        self.frame = frame
        self.cursor = cursor
    }

    fileprivate func show(_ picture: RFBClient.Picture, scale: Double, damage: CGRect?) {
        let alpha = hasRegions ? (source.vnc == nil ? "backdropKey" : "premultiplied") : "opaque"
        reading = true
        frame(picture, scale, needsReplay ? nil : damage, alpha)
        needsReplay = false
    }

    package func released() {
        reading = false
        source.sendNext()
        if needsReplay { source.replay(to: self) }
    }

    package func resize(width: Int, height: Int, scale: Double) {
        resizeRequest?.cancel()
        resizeRequest = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self?.source.fit(DisplayPixels(width: width & ~1, height: height & ~1, scale: scale))
        }
    }

    package func setRegions(_ active: Bool) {
        guard active != hasRegions else { return }
        hasRegions = active
        // VNC sends a full picture when the backdrop changes. In every other case
        // the display can be idle, so replay it with the new alpha interpretation.
        guard !source.refreshBackdrop() else { return }
        needsReplay = true
        if !reading { source.replay(to: self) }
    }

    /// The agent hides the taskbar while reporting windows. Only the first and last
    /// subscribers change that, even if the desktop temporarily has no windows.
    package func reportWindows(_ enabled: Bool, change: (Bool) -> Void) {
        let before = source.reporting
        reportsWindows = enabled
        if source.reporting != before { change(enabled) }
    }

    package func detach() {
        resizeRequest?.cancel()
        controls.focusLost()
        source.remove(self)
    }
}

/// The lock protects the pending picture and damage across the display reader and
/// the main queue. A nil rectangle forces a full redraw, including across resizes.
@MainActor
final class Redraw {
    private let pending = Mutex<(RFBClient.Picture, CGRect?)?>(nil)
    var deliver: () -> Void = {}

    nonisolated func offer(_ picture: RFBClient.Picture, damage: CGRect?) {
        let schedule = pending.withLock { pending in
            if let previous = pending {
                let changed = previous.1.flatMap { old in damage.map { old.union($0) } }
                pending = (picture, changed)
                return false
            }
            pending = (picture, damage)
            return true
        }
        if schedule { DispatchQueue.main.async { [self] in deliver() } }
    }

    func take() -> (RFBClient.Picture, CGRect?)? {
        pending.withLock { pending in
            defer { pending = nil }
            return pending
        }
    }
}
