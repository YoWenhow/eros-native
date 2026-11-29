// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "ZoomIsolation",
    platforms: [.iOS("27.0")],
    products: [.library(name: "ErosNative", targets: ["ZoomIsolation"])],
    dependencies: [
        .package(path: "../../Packages/ErosCore"),
        .package(path: "../../Packages/ErosServices"),
    ],
    targets: [
        .target(
            name: "ZoomIsolation",
            dependencies: [
                .product(name: "ErosCore", package: "ErosCore"),
                .product(name: "ErosServices", package: "ErosServices"),
            ],
            path: "Sources/ZoomIsolation"
        )
    ]
)
