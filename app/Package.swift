// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "diffLX",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "diffLX", targets: ["diffLX"]),
        .library(name: "DiffLXKit", targets: ["DiffLXKit"]),
    ],
    targets: [
        .target(
            name: "DiffLXKit",
            linkerSettings: [.linkedLibrary("sqlite3"), .linkedFramework("Security")]
        ),
        .executableTarget(
            name: "diffLX",
            dependencies: ["DiffLXKit"]
        ),
        .testTarget(
            name: "DiffLXKitTests",
            dependencies: ["DiffLXKit"]
        ),
    ],
    swiftLanguageModes: [.v5]
)
