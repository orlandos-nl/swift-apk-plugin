// swift-tools-version: 6.2
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "native-apk",
    platforms: [
        .macOS(.v14),
        .iOS(.v17)
    ],
    products: [
        .library(name: "native-activity", type: .dynamic, targets: ["native-activity"]),
    ],
    dependencies: [
        .package(path: "../native-app-glue"),
        .package(path: "../.."),
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.3.0"),
    ],
    targets: [
        .target(
            name: "native-activity",
            dependencies: [
                .product(name: "AndroidNativeAppGlue", package: "native-app-glue"),
                .product(name: "AndroidOpenGL", package: "native-app-glue")
            ],
            linkerSettings: [
                .linkedLibrary("android"),
                .linkedLibrary("EGL"),
                .linkedLibrary("GLESv1_CM"),
                .linkedLibrary("log")
            ]
        ),
    ]
)
