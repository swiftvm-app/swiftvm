import AppKit
import IOSurface
import Virtualization

/// VZ throttles an occluded view even when its pixels are on screen in another process.
final class DeskWindow: NSWindow {
    var hasViewer = false {
        didSet {
            if oldValue != hasViewer {
                NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self)
            }
        }
    }

    override var occlusionState: NSWindow.OcclusionState {
        hasViewer ? super.occlusionState.union(.visible) : super.occlusionState
    }
}

/// All viewers share one layer observation and one resize request for the primary display.
@MainActor
final class DeskDisplay {
    private unowned let desk: MachineDesk
    private var viewers: [UUID: (IOSurface, Double) -> Void] = [:]
    private var observations: [NSKeyValueObservation] = []
    private var last: (id: UInt32, seed: UInt32)?
    private(set) var pixels = CGSize.zero
    private var resizeOnFirstFrame: (() -> Void)?
    private var resize: Task<Void, Never>?
    private var resizingViewer: UUID?
    private var scale: Double
    var isEmpty: Bool { viewers.isEmpty }

    init(desk: MachineDesk) {
        self.desk = desk
        scale = desk.window.backingScaleFactor
    }

    func add(_ id: UUID, onFrame: @escaping (IOSurface, Double) -> Void) {
        viewers[id] = onFrame
        if viewers.count == 1 {
            desk.window.hasViewer = true
            observeTree()
        } else if let surface = current {
            onFrame(surface, scale)
        }
    }

    func remove(_ id: UUID) {
        viewers[id] = nil
        if resizingViewer == id { cancelResize() }
        if viewers.isEmpty { stop() }
    }

    func stop() {
        cancelResize()
        observations.removeAll()
        last = nil
        desk.window.hasViewer = false
    }

    private var current: IOSurface? {
        guard let surface = desk.view.layer.flatMap(MachineDesk.surface(in:)),
              surface.pixelFormat == MachineDesk.pixelFormat, surface.width > 0, surface.height > 0 else { return nil }
        return surface
    }

    /// VZ can replace the backing layer or temporarily duplicate a layer during resize.
    /// Always read the current tree, even when an old layer triggered the notification.
    private func observeTree() {
        guard desk.window.hasViewer else { return }
        observations.removeAll()
        func watch(_ layer: CALayer) {
            observations.append(layer.observe(\.contents) { [weak self] _, _ in
                DispatchQueue.main.async { self?.publish() }
            })
            observations.append(layer.observe(\.sublayers) { [weak self] _, _ in
                DispatchQueue.main.async { self?.observeTree() }
            })
            for child in layer.sublayers ?? [] { watch(child) }
        }
        observations.append(desk.view.observe(\.layer) { [weak self] _, _ in
            DispatchQueue.main.async { self?.observeTree() }
        })
        if let layer = desk.view.layer { watch(layer) }
        publish()
    }

    private func publish() {
        guard desk.window.hasViewer, let surface = current else { return }
        let stamp = (surface.surfaceID, surface.seed)
        if let last, last == stamp { return }
        last = stamp
        // A guest can round or ignore a requested mode. Match its actual picture so VZ
        // doesn't letterbox the hidden view and offset pointer events near the edges.
        let size = CGSize(width: surface.width, height: surface.height)
        if size != pixels {
            pixels = size
            let backing = desk.window.backingScaleFactor
            desk.window.setContentSize(NSSize(width: size.width / backing, height: size.height / backing))
            desk.window.contentView?.layoutSubtreeIfNeeded()
            resizeOnFirstFrame?()
        }
        for send in viewers.values { send(surface, scale) }
    }

    private func cancelResize() {
        resizeOnFirstFrame = nil
        resize?.cancel()
    }

    func requestSize(_ size: CGSize, scale: Double, from id: UUID, onError: @escaping (Error) -> Void) {
        cancelResize()
        resizingViewer = id
        // A Mac display can report its boot size before it accepts a resize. Keep the
        // latest request until the guest has drawn its first frame.
        if pixels == .zero, desk.virtualMachine.graphicsDevices.first is VZMacGraphicsDevice {
            resizeOnFirstFrame = { [weak self] in
                self?.requestSize(size, scale: scale, from: id, onError: onError)
            }
            return
        }
        resize = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard let self, desk.virtualMachine.state == .running,
                  let display = desk.virtualMachine.graphicsDevices.first?.displays.first else { return }
            do {
                if display.sizeInPixels != size { try display.reconfigure(sizeInPixels: size) }
                if self.scale != scale {
                    self.scale = scale
                    last = nil
                    publish()
                }
            } catch { onError(error) }
        }
    }
}
