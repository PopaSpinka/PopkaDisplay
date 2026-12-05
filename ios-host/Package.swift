// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PopkaDisplayHost",
    platforms: [.iOS(.v15)],
    products: [
        .library(name: "PopkaDisplayHost", type: .dynamic, targets: ["PopkaDisplayHost"])
    ],
    targets: [
        .target(
            name: "PDLoader",
            path: "Sources/PDLoader",
            publicHeadersPath: "include"
        ),
        .target(
            name: "PopkaDisplayHost",
            dependencies: ["PDLoader"],
            path: "Sources/PopkaDisplayHost",
            linkerSettings: [
                .linkedFramework("ReplayKit"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("Network"),
                .linkedFramework("CryptoKit")
            ]
        )
    ],
    swiftLanguageVersions: [.v5]
)
