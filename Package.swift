// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "SamplePanel",
    platforms: [
        .macOS(.v27)
    ],
    products: [
        .library(
            name: "GlintCore",
            targets: ["GlintCore"]
        ),
        .executable(
            name: "SamplePanel",
            targets: ["GlintApp"]
        )
    ],
    targets: [
        .target(
            name: "GlintCore",
            path: "Sources/GlintCore",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("AVFAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("Accelerate"),
                .linkedFramework("CoreML"),
                .linkedFramework("CreateMLComponents"),
                .linkedFramework("CoreServices"),
                .linkedFramework("IOKit")
            ]
        ),
        .executableTarget(
            name: "GlintApp",
            dependencies: ["GlintCore"],
            path: "Sources/GlintApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .testTarget(
            name: "GlintCoreTests",
            dependencies: ["GlintCore"],
            path: "Tests/GlintCoreTests"
        )
    ]
)
