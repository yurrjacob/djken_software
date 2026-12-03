// swift-tools-version:5.9
import PackageDescription
let package = Package(
    name: "ROLLBOX",
    platforms: [.macOS(.v14)],
    targets: [.executableTarget(name: "ROLLBOX", path: "Sources/ROLLBOX", swiftSettings: [.unsafeFlags(["-Ounchecked"])])]
)
