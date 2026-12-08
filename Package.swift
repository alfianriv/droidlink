// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "DroidLink",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "DroidLink"),
    ]
)
