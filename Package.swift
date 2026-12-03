// swift-tools-version:5.9
import PackageDescription
let package = Package(
    name: "ROLLBOX",
    platforms: [.macOS("14.2")],
    targets: [
        // Ableton Link (GPL-2.0-or-later), via its C wrapper
        .target(name: "ABLLink", path: "Vendor/link",
                sources: ["extensions/abl_link/src/abl_link.cpp"],
                publicHeadersPath: "extensions/abl_link/include",
                cxxSettings: [.headerSearchPath("include"), .headerSearchPath("modules/asio-standalone/asio/include"),
                              .define("LINK_PLATFORM_MACOSX", to: "1")]),
        .executableTarget(name: "ROLLBOX", dependencies: ["ABLLink"], path: "Sources/ROLLBOX", swiftSettings: [.unsafeFlags(["-Ounchecked"])]),
    ],
    cxxLanguageStandard: .cxx17
)
