import AppKit
import CoreVideo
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
    private var viewers: [UUID: (send: (IOSurface, Double) -> Void, fail: (Error) -> Void)] = [:]
    private var link: CADisplayLink?
    private var metal: DeskMetal?
    private var drawing: Task<Void, Never>?
    private var current: IOSurface?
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

    func add(_ id: UUID, onFrame: @escaping (IOSurface, Double) -> Void, onError: @escaping (Error) -> Void) {
        viewers[id] = (onFrame, onError)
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
        stopMetal()
        current = nil
        last = nil
        desk.window.hasViewer = false
    }

    private func stopMetal() {
        link?.invalidate()
        link = nil
        drawing?.cancel()
        drawing = nil
        metal = nil
    }

    /// Metal presents without changing CALayer.contents. Check for damage once per refresh
    /// only while someone is watching, with at most one GPU submission in flight.
    @objc private func refresh() {
        guard drawing == nil, link != nil else { return }
        drawing = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer { if !Task.isCancelled { drawing = nil } }
            guard case .metal(let source) = desk.picture, let size = desk.guestSize,
                  source.drawableSize.width > 0, source.drawableSize.height > 0 else { return }
            do {
                if metal?.source !== source || metal?.size != size {
                    metal = try DeskMetal(source: source, size: size, output: .viewer)
                }
                guard let surface = try await metal?.render(), !Task.isCancelled,
                      case .metal(let layer) = desk.picture, layer === source, desk.guestSize == size else { return }
                send(surface)
            } catch {
                guard !Task.isCancelled else { return }
                for viewer in viewers.values { viewer.fail(error) }
            }
        }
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
        guard desk.window.hasViewer else { return }
        let picture = desk.picture
        if case .metal = picture {
            if link == nil {
                current = nil
                last = nil
                link = (desk.window.screen ?? NSScreen.main)?.displayLink(target: self, selector: #selector(refresh))
                link?.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60)
                link?.add(to: .main, forMode: .common)
            }
            refresh()
            return
        }
        stopMetal()
        guard case .surface(let surface) = picture, surface.pixelFormat == kCVPixelFormatType_32BGRA,
              surface.bytesPerElement == 4, surface.width > 0, surface.height > 0 else {
            current = nil
            last = nil
            return
        }
        let stamp = (surface.surfaceID, surface.seed)
        if let last, last == stamp { return }
        last = stamp
        send(surface)
    }

    private func send(_ surface: IOSurface) {
        current = surface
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
        for viewer in viewers.values { viewer.send(surface, scale) }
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
                    if let current { send(current) }
                }
            } catch { onError(error) }
        }
    }
}
