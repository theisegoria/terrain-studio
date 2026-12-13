// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TerrainStudio",
    platforms: [.macOS("27.0"), .iOS("27.0")],
    products: [
        .library(name: "StudioKit", targets: ["StudioKit"]),
        .library(name: "CompanionFormat", targets: ["CompanionFormat"]),
        .executable(name: "terrain-studio", targets: ["CommandLineTool"])
    ],
    targets: [
        .systemLibrary(name: "TerrainWater", path: "Runtime"),
        // Capture file types shared with the iPhone companion. Builds for macOS and iOS.
        .target(name: "CompanionFormat", path: "Sources/CompanionFormat"),
        .target(name: "StudioKit", dependencies: ["TerrainWater", "CompanionFormat"], path: "Sources/Kit"),
        .executableTarget(name: "CommandLineTool", dependencies: ["StudioKit"], path: "Sources/CLI"),
        .testTarget(name: "KitTests", dependencies: ["StudioKit"], path: "Tests/KitTests"),
        .testTarget(name: "CompanionFormatTests", dependencies: ["CompanionFormat", "StudioKit"],
                    path: "Tests/CompanionFormatTests")
    ]
)
