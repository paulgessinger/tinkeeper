// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "label-reading",
    platforms: [.macOS("27.0")],
    targets: [
        .executableTarget(name: "label-reading", swiftSettings: [.swiftLanguageMode(.v6)])
    ]
)
