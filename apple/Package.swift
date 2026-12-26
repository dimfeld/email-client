// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "EmailCheckCore",
    platforms: [.macOS(.v14), .iOS(.v17)],
    targets: [
        .target(name: "EmailCheckCore"),
        .testTarget(name: "EmailCheckCoreTests", dependencies: ["EmailCheckCore"]),
    ]
)
