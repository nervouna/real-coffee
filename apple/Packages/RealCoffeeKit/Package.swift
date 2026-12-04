// swift-tools-version: 6.0
import Foundation
import PackageDescription

let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let rustLibraryPath = packageRoot
    .appendingPathComponent("../../.rust-artifacts/macos/librc_ffi.a")
    .standardizedFileURL
    .path

let package = Package(
    name: "RealCoffeeKit",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "RealCoffeeKit",
            targets: ["RealCoffeeKit"]
        ),
    ],
    targets: [
        .systemLibrary(
            name: "RealCoffeeFFI",
            path: "Sources/RealCoffeeFFI/generated"
        ),
        .target(
            name: "RealCoffeeKit",
            dependencies: ["RealCoffeeFFI"],
            linkerSettings: [
                .unsafeFlags([rustLibraryPath]),
                .linkedFramework("Security"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("LocalAuthentication"),
                .linkedFramework("AppKit"),
                .linkedFramework("AuthenticationServices"),
            ]
        ),
        .testTarget(
            name: "RealCoffeeKitTests",
            dependencies: ["RealCoffeeKit"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
