// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "zapr",
    platforms: [.macOS(.v13), .iOS(.v15)],
    products: [
        .executable(name: "zapr", targets: ["zapr"]),
        // The in-app runtime. `zapr run` injects it at launch, so an app needs this product only
        // to hot reload when it is started some other way (from Xcode, or by a tap on the icon).
        .library(name: "ZaprRuntime", targets: ["ZaprRuntime"]),
    ],
    targets: [
        .executableTarget(
            name: "zapr",
            dependencies: ["ZaprHost"]
        ),
        .target(
            name: "ZaprHost",
            resources: [
                // The runtime's source travels inside the `zapr` binary and is compiled for the
                // simulator's SDK on first use. No prebuilt binary ships with the tool.
                .embedInCode("Resources/zapr_runtime.m"),
            ]
        ),
        .target(
            name: "ZaprRuntime",
            path: "Sources/ZaprRuntime",
            publicHeadersPath: "include"
        ),
        .testTarget(
            name: "ZaprHostTests",
            dependencies: ["ZaprHost"]
        ),
    ]
)
