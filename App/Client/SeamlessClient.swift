import AppKit
import SwiftVMProtocol
import XPC

final class SeamlessClient: SeamlessDisplay {
    private typealias Key = DisplayMessage
    private let client: DisplayClient
    private(set) var windowList: DisplayWindowList?
    private var regions: [Int64: CGRect] = [:]
    private var reportingRegions = false
    private var request: Int64 = 0
    private var hits: [Int64: CheckedContinuation<Bool, Never>] = [:]
    private var fallback: Task<Void, Never>?

    init(client: DisplayClient) {
        self.client = client
    }

    func begin(_ session: SeamlessSession) {
        client.onEnd = { [weak session] in session?.onEnd?($0) }
        client.onAttach = { [weak self] in self?.reportWindows(true) }
        client.onDisconnect = { [weak self, weak session] in
            guard let self else { return }
            for hit in hits.values { hit.resume(returning: false) }
            hits.removeAll()
            windowList = nil
            session?.update()
        }
        client.onWindowMessage = { [weak self, weak session] what, message in
            guard let self else { return }
            if what == Key.hit {
                let request = xpc_dictionary_get_int64(message, Key.request)
                hits.removeValue(forKey: request)?.resume(returning: xpc_dictionary_get_bool(message, Key.titleBar))
            } else {
                windowList = DisplayWindowList(message)
                session?.scheduleUpdate()
            }
        }
        client.start()
    }

    func finish() {
        fallback?.cancel()
        client.onFrame = nil
        regions.removeAll()
        sendRegions()
        reportWindows(false)
        client.stop()
    }

    private func reportWindows(_ enabled: Bool) {
        client.send(Key.windows) { xpc_dictionary_set_bool($0, Key.enabled, enabled) }
    }

    func afterDisplayUpdate(_ body: @escaping @MainActor () -> Void) {
        client.onFrame = { [weak self] in
            self?.fallback?.cancel()
            self?.client.onFrame = nil
            body()
        }
        // The window list can arrive just after the last picture of an idle desktop.
        fallback = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            self?.client.onFrame?()
        }
    }

    func makeWindow(for id: Int64) -> SeamlessWindow? {
        let view = MachineDisplayView(client: client, region: .zero)
        let window = SeamlessWindow(guestID: id, regionView: view) { [weak self] region in
            view.region = region
            self?.setRegion(region, for: id)
        } close: { [weak self] in
            self?.setRegion(nil, for: id)
        }
        window.isTitleBar = { [weak self] point in
            await self?.isTitleBar(of: id, at: point) ?? false
        }
        return window
    }

    private func setRegion(_ region: CGRect?, for id: Int64) {
        regions[id] = region
        guard !reportingRegions else { return }
        // Opening, moving and closing several windows replaces the whole list once.
        reportingRegions = true
        DispatchQueue.main.async { [weak self] in
            self?.reportingRegions = false
            self?.sendRegions()
        }
    }

    private func sendRegions() {
        client.send(Key.regions) { message in
            let array = xpc_array_create_empty()
            for (id, region) in regions {
                let item = xpc_dictionary_create_empty()
                xpc_dictionary_set_int64(item, Key.windowID, id)
                Key.setPoint(region.origin, in: item)
                xpc_dictionary_set_int64(item, Key.width, Int64(region.width))
                xpc_dictionary_set_int64(item, Key.height, Int64(region.height))
                xpc_array_append_value(array, item)
            }
            xpc_dictionary_set_value(message, Key.regions, array)
        }
    }

    private func isTitleBar(of id: Int64, at point: CGPoint) async -> Bool {
        request += 1
        let number = request
        return await withCheckedContinuation { result in
            hits[number] = result
            client.send(Key.hitTest) { message in
                xpc_dictionary_set_int64(message, Key.request, number)
                xpc_dictionary_set_int64(message, Key.windowID, id)
                Key.setPoint(point, in: message)
            }
            // Never strand a held click if the guest stopped reporting windows.
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                self?.hits.removeValue(forKey: number)?.resume(returning: false)
            }
        }
    }

    func requestDisplaySize(width: Int, height: Int, scale: Double) {
        client.resize(DisplayPixels(width: width, height: height, scale: scale))
    }

    func activate(_ id: Int64) {
        client.send(Key.activateWindow) { xpc_dictionary_set_int64($0, Key.windowID, id) }
    }

    func move(_ id: Int64, to origin: (x: Int, y: Int)) {
        client.send(Key.moveWindow) { message in
            xpc_dictionary_set_int64(message, Key.windowID, id)
            Key.setPoint(CGPoint(x: origin.x, y: origin.y), in: message)
        }
    }

    func resize(_ id: Int64, to frame: (x: Int, y: Int, width: Int, height: Int)) {
        client.send(Key.resizeWindow) { message in
            xpc_dictionary_set_int64(message, Key.windowID, id)
            Key.setPoint(CGPoint(x: frame.x, y: frame.y), in: message)
            xpc_dictionary_set_int64(message, Key.width, Int64(frame.width))
            xpc_dictionary_set_int64(message, Key.height, Int64(frame.height))
        }
    }

    func pressStart() {
        // The left Command key maps to the Windows key, including its side bit.
        client.key("flagsChanged", code: 0x37, flags: [.command, .init(rawValue: 0x08)])
        client.key("flagsChanged", code: 0x37, flags: [])
    }

    func pressEscape() {
        client.key("down", code: 0x35, flags: [])
        client.key("up", code: 0x35, flags: [])
    }
}

private extension DisplayWindowList {
    init?(_ message: xpc_object_t) {
        typealias Key = DisplayMessage
        let width = Int(xpc_dictionary_get_int64(message, Key.width))
        let height = Int(xpc_dictionary_get_int64(message, Key.height))
        // A guest controls this scale, including while a window is being dragged.
        // Keep conversion of point offsets back to guest pixels within integer range.
        guard (1...16384).contains(width), (1...16384).contains(height),
              let array = xpc_dictionary_get_array(message, Key.windows) else { return nil }
        var seen = Set<Int64>()
        let windows = (0..<min(64, xpc_array_get_count(array))).compactMap { index -> DisplayWindow? in
            guard let item = xpc_array_get_dictionary(array, index) else { return nil }
            let id = xpc_dictionary_get_int64(item, Key.windowID)
            let rect = Key.rect(item)
            guard let x = Int32(exactly: rect.origin.x), let y = Int32(exactly: rect.origin.y),
                  let w = Int32(exactly: rect.size.width), let h = Int32(exactly: rect.size.height),
                  w > 0, h > 0, seen.insert(id).inserted else { return nil }
            return DisplayWindow(
                id: id, title: Key.string(item, Key.title) ?? "", x: Int(x), y: Int(y), width: Int(w), height: Int(h),
                isPopup: xpc_dictionary_get_bool(item, Key.popup), isMaximized: xpc_dictionary_get_bool(item, Key.maximized),
                isResizable: xpc_dictionary_get_bool(item, Key.resizable), isFocused: xpc_dictionary_get_bool(item, Key.focused)
            )
        }
        self.init(width: width, height: height, windows: windows)
    }
}
