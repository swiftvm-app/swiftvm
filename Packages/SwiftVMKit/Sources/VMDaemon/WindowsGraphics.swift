import Foundation
import Observation
import QEMUEngine

/// What Windows machines that draw with the Mac's GPU replay their Direct3D on: the D3DMetal the user
/// installed for Direct3D 12, whether Rosetta is there to run it, and the setting that keeps every
/// machine on DXMT instead. Machines take it as they start.
@MainActor @Observable
public final class WindowsGraphics {
    /// The folder the app keeps its copy of D3DMetal in.
    let directory: URL
    /// The copy of D3DMetal, if one is installed and whole.
    public private(set) var d3dMetal: URL?
    public private(set) var hasRosetta = false

    private let settings: HostSettings

    init(directory: URL, settings: HostSettings) {
        self.settings = settings
        self.directory = directory
        refresh()
    }

    /// Looks again at what may have changed outside the app: Rosetta, and the copy of D3DMetal.
    public func refresh() {
        d3dMetal = D3DMetal.installed(in: directory)
        hasRosetta = D3DMetal.isRosettaInstalled()
    }

    /// Checking Rosetta launches a process and waits for it to exit.
    func refresh() async {
        let directory = directory
        (d3dMetal, hasRosetta) = await Task.detached {
            (D3DMetal.installed(in: directory), D3DMetal.isRosettaInstalled())
        }.value
    }

    /// What Windows machines go by, as it was when the app last looked.
    public var host: DirectXHost {
        DirectXHost(d3dMetalFramework: d3dMetal, hasRosetta: hasRosetta, prefersDXMT: settings.prefersDXMT)
    }

    /// What a Windows machine that starts now goes by, as this Mac is at this moment. Looks again first,
    /// so it isn't for a view to call while it draws: views take ``host``.
    func currentHost() -> DirectXHost {
        refresh()
        return host
    }

    public var d3dMetalVersion: String? {
        d3dMetal.flatMap(D3DMetal.version(of:))
    }

    /// Keeps a copy of the D3DMetal in `chosen`: the Game Porting Toolkit's disk image, a folder of it,
    /// or the framework itself.
    public func installD3DMetal(from chosen: URL) async throws {
        let directory = directory
        // A copy of some hundred megabytes, possibly off the disk image.
        _ = try await Task.detached { try D3DMetal.install(from: chosen, into: directory) }.value
        await refresh()
    }

    public func removeD3DMetal() async throws {
        let directory = directory
        try await Task.detached { try D3DMetal.remove(from: directory) }.value
        await refresh()
    }

    public func installRosetta() async throws {
        do {
            try await D3DMetal.installRosetta()
        } catch {
            await refresh()
            throw error
        }
        await refresh()
    }
}
