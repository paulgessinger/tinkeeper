// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "label-reading",
    platforms: [.macOS("27.0")],
    targets: [
        .executableTarget(
            name: "label-reading", dependencies: ["TinkeeperRules"], swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Made by rules.sh
        .target(name: "TinkeeperRules", dependencies: ["TinkeeperRulesFFI"], path: "rules/TinkeeperRules"),
        .binaryTarget(name: "TinkeeperRulesFFI", path: "rules/TinkeeperRulesFFI.xcframework"),
    ]
)
