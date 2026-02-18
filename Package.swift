// swift-tools-version: 6.2
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "swift-apk-plugin",
    platforms: [
        .macOS(.v14),
        .iOS(.v17)
    ],
    products: [
        .executable(name: "apktool", targets: ["apktool"]),
        .plugin(name: "BundleAPK", targets: ["BundleAPK"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.3.0"),
    ],
    targets: [
        .executableTarget(name: "apktool", dependencies: [
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
        ]),
        .plugin(
            name: "BundleAPK",
            capability: .command(
                intent: .custom(
                    verb: "bundle-apk",
                    description: "Build and package a Swift native Android APK"
                ),
                permissions: [
                    .writeToPackageDirectory(reason: "Writes built APK and intermediate build artifacts")
                ]
            ),
            dependencies: [.target(name: "apktool")]
        )
    ]
)
