// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TerrainStudio",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "StudioKit", targets: ["StudioKit"]),
        .executable(name: "terrain-studio", targets: ["CommandLineTool"])
    ],
    targets: [
        .systemLibrary(name: "TerrainWater", path: "Runtime"),
        .target(name: "StudioKit", dependencies: ["TerrainWater"], path: "Sources/Kit"),
        .executableTarget(name: "CommandLineTool", dependencies: ["StudioKit"], path: "Sources/CLI"),
        .testTarget(name: "KitTests", dependencies: ["StudioKit"], path: "Tests/KitTests")
    ]
)
