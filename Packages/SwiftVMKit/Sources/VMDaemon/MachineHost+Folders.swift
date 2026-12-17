import AppKit
import Installers
import VMCore

extension MachineHost {
    /// Where the folder for downloads is kept when it isn't the default one.
    static let downloadsDirectoryKey = "downloadsDirectory"

    /// Looks at the library again whenever a disk is connected, taken away or renamed: machines and
    /// templates that are kept on it come and go with it.
    func watchVolumes() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.library.load()
                    self?.templates.load()
                }
            }
        }
    }

    /// Has new machines created in `folder` from now on, or in the default folder again with `nil`.
    public func setMachinesDirectory(_ folder: URL?) throws {
        try library.setMachinesDirectory(folder)
    }

    /// Keeps downloads in `folder` from now on, or in the default folder again with `nil`. What was
    /// downloaded before stays where it is: machines may have an installer disc from there plugged in.
    public func setDownloadsDirectory(_ folder: URL?) throws {
        if let folder {
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            } catch {
                throw VMError.invalidConfiguration("Downloads can't be kept in “\((folder.path as NSString).abbreviatingWithTildeInPath)”: \(error.localizedDescription)")
            }
            UserDefaults.standard.set(folder.standardizedFileURL.path, forKey: Self.downloadsDirectoryKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.downloadsDirectoryKey)
        }
        downloader.cacheDirectory = folder?.standardizedFileURL ?? ImageDownloader.defaultCacheDirectory
    }

    public var isUsingDefaultDownloadsDirectory: Bool {
        downloader.cacheDirectory.standardizedFileURL.path == ImageDownloader.defaultCacheDirectory.standardizedFileURL.path
    }
}
