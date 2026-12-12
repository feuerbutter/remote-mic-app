// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SayAllControl",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "ControlCore",
            path: ".",
            exclude: [
                "Mac/Info.plist", "Package.swift", "Phone", "README.md", "SayAllControl.xcodeproj",
                "Shared/ControlLabels.swift", "Shared/LiveDictation.swift", "Tests", "Watch",
            ],
            sources: ["Mac", "Shared"]
        ),
        .testTarget(name: "ControlCoreTests", dependencies: ["ControlCore"], path: "Tests")
    ],
    swiftLanguageModes: [.v5]
)
