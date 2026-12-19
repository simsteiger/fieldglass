// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Fieldglass",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "FieldglassCore", type: .static, targets: ["FieldglassCore"]),
        .executable(name: "Fieldglass", targets: ["FieldglassApp"]),
    ],
    targets: [
        .target(
            name: "FieldglassCore",
            path: "Sources/FieldglassCore"
        ),
        .executableTarget(
            name: "FieldglassApp",
            dependencies: ["FieldglassCore"],
            path: "Sources/FieldglassApp"
        ),
        .testTarget(
            name: "FieldglassCoreTests",
            dependencies: ["FieldglassCore"],
            path: "Tests/FieldglassCoreTests"
        ),
    ]
)
