// swift-tools-version:5.9
import PackageDescription
let package = Package(
    name: "ROLLBOX",
    platforms: [.macOS("14.2")],
    targets: [.executableTarget(name: "ROLLBOX", path: "Sources/ROLLBOX", swiftSettings: [.unsafeFlags(["-Ounchecked"])])]
)
