// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RealCoffeeKit",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        .library(
            name: "RealCoffeeKit",
            targets: ["RealCoffeeKit"]
        ),
    ],
    targets: [
        .binaryTarget(
            name: "RealCoffeeFFI",
            path: "../../.rust-artifacts/RealCoffeeFFI.xcframework"
        ),
        .target(
            name: "RealCoffeeKit",
            dependencies: ["RealCoffeeFFI"],
            linkerSettings: [
                .linkedFramework("Security"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("LocalAuthentication"),
                .linkedFramework("AuthenticationServices"),
                .linkedFramework("AppKit", .when(platforms: [.macOS])),
                .linkedFramework("UIKit", .when(platforms: [.iOS])),
            ]
        ),
        .testTarget(
            name: "RealCoffeeKitTests",
            dependencies: ["RealCoffeeKit"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
