// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SwiftVMKit",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "VMCore", targets: ["VMCore"]),
        .library(name: "VMDaemon", targets: ["VMDaemon"]),
        .library(name: "VZEngine", targets: ["VZEngine"]),
        .library(name: "QEMUEngine", targets: ["QEMUEngine"]),
        .library(name: "FileSharing", targets: ["FileSharing"]),
        .library(name: "VMNetworking", targets: ["VMNetworking"]),
        .library(name: "SSHIntegration", targets: ["SSHIntegration"]),
        .library(name: "DiskTools", targets: ["DiskTools"]),
        .library(name: "Installers", targets: ["Installers"]),
        .library(name: "VMControl", targets: ["VMControl"]),
        .library(name: "GuestChannel", targets: ["GuestChannel"]),
        .library(name: "AgentControl", targets: ["AgentControl"]),
        .library(name: "GuestAgentMac", targets: ["GuestAgentMac"]),
        .executable(name: "swiftvm", targets: ["SwiftVMCLI"]),
        .executable(name: "swiftvm-agent", targets: ["swiftvm-agent"]),
    ],
    dependencies: [
        .package(path: "../SwiftVMProtocol"),
    ],
    targets: [
        .target(name: "GuestChannel"),
        // The guest agent for macOS guests. It runs inside a virtual machine, not on the host.
        .target(name: "GuestAgentMac", dependencies: ["GuestChannel"]),
        .executableTarget(name: "swiftvm-agent", dependencies: ["GuestAgentMac"]),
        .target(name: "VMCore", dependencies: ["GuestChannel", "SwiftVMProtocol"]),
        .target(name: "DiskTools", dependencies: ["VMCore", "SwiftVMProtocol"]),
        .target(name: "VMNetworking", dependencies: ["SwiftVMProtocol"]),
        .target(name: "SSHIntegration", dependencies: ["VMCore"]),
        .target(
            name: "Installers",
            dependencies: ["VMCore", "DiskTools", "GuestChannel", "SwiftVMProtocol"],
            resources: [.process("Resources")]
        ),
        .target(name: "VZEngine", dependencies: ["VMCore", "VMNetworking", "DiskTools", "SwiftVMProtocol"]),
        // Shares the Mac's folders with guests that have no device for it, over WebDAV.
        .target(name: "FileSharing"),
        // Runs Windows guests on QEMU, which the app carries in Contents/Helpers.
        .target(name: "GuestDisplayBridge"),
        .target(name: "QEMUEngine", dependencies: ["VMCore", "VMNetworking", "DiskTools", "GuestChannel", "GuestDisplayBridge", "SwiftVMProtocol"]),
        .target(name: "VMControl", dependencies: ["SwiftVMProtocol", "GuestChannel"]),
        .target(
            name: "VMDaemon",
            dependencies: [
                "VMCore", "VZEngine", "QEMUEngine", "VMNetworking", "SSHIntegration",
                "Installers", "FileSharing", "VMControl", "DiskTools", "GuestChannel", "AgentControl", "SwiftVMProtocol",
            ]
        ),
        // What `swiftvm control` and `swiftvm mcp` ask of a machine's desktop, done in the app.
        .target(name: "AgentControl", dependencies: ["VMCore", "SwiftVMProtocol", "GuestChannel"]),
        // Not named `swiftvm`: a target's build folder is named after it, and on a disk that doesn't tell
        // upper case from lower, that of the app's `SwiftVM` target would be the same folder. Builds that
        // have both, such as SourceKit-LSP's, then compile the app with this tool's file map.
        .executableTarget(name: "SwiftVMCLI", dependencies: ["VMControl", "SwiftVMProtocol", "GuestChannel", "VMDaemon"], path: "Sources/swiftvm", resources: [.embedInCode("Resources/SKILL.md")]),
        .testTarget(name: "GuestChannelTests", dependencies: ["GuestChannel"]),
        .testTarget(name: "GuestAgentMacTests", dependencies: ["GuestAgentMac", "GuestChannel"]),
        .testTarget(name: "VMCoreTests", dependencies: ["VMCore", "GuestChannel", "SwiftVMProtocol"]),
        .testTarget(
            name: "VMDaemonTests",
            dependencies: [
                "VMDaemon", "VMCore", "VMControl", "SSHIntegration", "VZEngine", "AgentControl",
                "DiskTools", "Installers", "SwiftVMProtocol", "VMNetworking",
            ]
        ),
        .testTarget(name: "DiskToolsTests", dependencies: ["DiskTools", "SwiftVMProtocol"]),
        .testTarget(name: "SSHIntegrationTests", dependencies: ["SSHIntegration"]),
        .testTarget(name: "InstallersTests", dependencies: ["Installers", "DiskTools", "GuestChannel"]),
        .testTarget(name: "VMNetworkingTests", dependencies: ["VMNetworking", "SwiftVMProtocol"]),
        .testTarget(name: "VMControlTests", dependencies: ["VMControl", "SwiftVMProtocol"]),
        .testTarget(name: "AgentControlTests", dependencies: ["AgentControl", "VMControl", "SwiftVMProtocol", "VMCore", "GuestChannel"]),
        .testTarget(name: "SwiftVMCLITests", dependencies: ["SwiftVMCLI", "VMControl", "SwiftVMProtocol", "GuestChannel"]),
        .testTarget(name: "VZEngineTests", dependencies: ["VZEngine", "VMCore", "SwiftVMProtocol"]),
        .testTarget(name: "QEMUEngineTests", dependencies: ["QEMUEngine", "VMCore", "GuestChannel", "SwiftVMProtocol"]),
        .testTarget(name: "FileSharingTests", dependencies: ["FileSharing"]),
    ]
)
