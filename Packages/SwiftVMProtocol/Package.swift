// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SwiftVMProtocol",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "SwiftVMProtocol", targets: ["SwiftVMProtocol"]),
    ],
    targets: [
        .target(name: "SwiftVMProtocol"),
        .testTarget(
            name: "SwiftVMProtocolTests",
            dependencies: ["SwiftVMProtocol"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
