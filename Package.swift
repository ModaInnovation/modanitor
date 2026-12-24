// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "modaNitor",
    defaultLocalization: "en",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/ModaInnovation/ModaKit.git", exact: "0.5.3"),
    ],
    targets: [
        .executableTarget(
            name: "modaNitor",
            dependencies: [
                .product(name: "ModaDesign", package: "ModaKit"),
                .product(name: "ModaAppCore", package: "ModaKit"),
                .product(name: "ModaDiagnostics", package: "ModaKit"),
                .product(name: "ModaUpdate", package: "ModaKit"),
            ],
            path: "Sources/modaNitor"
        ),
        .testTarget(name: "modaNitorTests", dependencies: ["modaNitor"]),
    ],
    swiftLanguageModes: [.v5]
)
