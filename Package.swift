// swift-tools-version: 6.2
// Build the macOS meeting command with Swift Package Manager.
import PackageDescription

let package = Package(
    name: "Meeting",
    platforms: [.macOS(.v26)],
    targets: [.executableTarget(name: "Meeting")]
)
