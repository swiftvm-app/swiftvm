import AppKit
import GuestChannel
import Observation
import VMCore

extension VirtualMachine: SeamlessDisplay {
    var windowList: DisplayWindowList? {
        guard let list = agent.windows else { return nil }
        return DisplayWindowList(width: list.width, height: list.height, windows: list.windows.map {
            DisplayWindow(
                id: $0.id, title: $0.title, x: $0.x, y: $0.y, width: $0.width, height: $0.height,
                isPopup: $0.isPopup, isMaximized: $0.isMaximized, isResizable: $0.isResizable, isFocused: $0.isFocused
            )
        })
    }

    func begin(_ session: SeamlessSession) {
        watchState(session)
        agent.reportWindows(true)
    }

    private func watchState(_ session: SeamlessSession) {
        withObservationTracking {
            _ = state
        } onChange: { [weak self, weak session] in
            Task { @MainActor in
                guard let self, let session, session.isRunning else { return }
                if self.state.isActive { self.watchState(session) }
                else { session.onEnd?(nil) }
            }
        }
    }

    func finish() { agent.reportWindows(false) }

    func makeWindow(for id: Int64) -> SeamlessWindow? {
        guard let view = makeRegionView() else { return nil }
        let window = SeamlessWindow(guestID: id, regionView: view, crop: { view.region = $0 }, close: { view.close() })
        window.isTitleBar = { [agent] point in
            await agent.isTitleBar(of: id, x: Int(point.x), y: Int(point.y))
        }
        return window
    }

    func activate(_ id: Int64) { agent.activateWindow(id) }

    func move(_ id: Int64, to origin: (x: Int, y: Int)) {
        agent.moveWindow(id, x: origin.x, y: origin.y)
    }

    func resize(_ id: Int64, to frame: (x: Int, y: Int, width: Int, height: Int)) {
        agent.resizeWindow(id, x: frame.x, y: frame.y, width: frame.width, height: frame.height)
    }

    func pressStart() {
        Task { try? await pressKeys(GuestJob.Keys(keys: ["win"])) }
    }

    func pressEscape() {
        Task { try? await pressKeys(GuestJob.Keys(keys: ["escape"])) }
    }
}
