import Foundation

/// What SwiftVM puts into its images for GitHub jobs, each in the version the image was tried with.
public enum RunnerImageDownloads {
    /// Apple's installer format, signed by Homebrew. It brings Homebrew itself, which updates itself from then on.
    public static let homebrew = RemoteImage(
        url: URL(string: "https://github.com/Homebrew/brew/releases/download/7.0.22/Homebrew.pkg")!,
        sha256: "0c3529197e5e62c636ccb5522251a81488adbeaedf533726a2ef6f8f982c7d00"
    )

    /// Git for Windows, with its bash.
    public static let git = RemoteImage(
        url: URL(string: "https://github.com/git-for-windows/git/releases/download/v2.56.1.windows.2/Git-2.56.1.2-arm64.exe")!,
        sha256: "5ff5bb442ad5cfead030b4a3e490dc7e7d74b83f3a6b1ed85c8e66529c36cbff"
    )

    public static let powerShell = RemoteImage(
        url: URL(string: "https://github.com/PowerShell/PowerShell/releases/download/v7.7.1/PowerShell-7.7.1-win-arm64.zip")!,
        sha256: "b0717912547d5ec7c1cf02ab61543fe1034ac6d1e91a4bba96d317cab5b9fe42"
    )

    /// The installer of Visual Studio Build Tools, which downloads the rest from Microsoft and checks it.
    public static let buildTools = RemoteImage(
        url: URL(string: "https://download.visualstudio.microsoft.com/download/pr/9c7f87fc-cb71-46b9-8031-d25fdb20ff5a/dea6ceb162acfebec31d8e3b64f9e6b03dd7383cc43352061ea8d55217a71129/vs_BuildTools.exe")!,
        sha256: "dea6ceb162acfebec31d8e3b64f9e6b03dd7383cc43352061ea8d55217a71129"
    )
}
