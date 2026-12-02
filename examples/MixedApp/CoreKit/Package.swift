// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CoreKit",
    platforms: [.iOS(.v16)],
    products: [.library(name: "CoreKitSwift", targets: ["CoreKitSwift"])],
    targets: [
        .target(
            name: "CBase",
            cSettings: [
                .define("CBASE_SCALE", to: "7"),
                .headerSearchPath("internal"),
            ]),
        .target(
            name: "CoreKitSwift",
            dependencies: ["CBase"],
            swiftSettings: [
                .unsafeFlags(["-Xfrontend", "-enable-implicit-dynamic",
                              "-Xfrontend", "-enable-private-imports"],
                             .when(configuration: .debug))
            ]),
    ]
)
