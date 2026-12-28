// swift-tools-version: 5.9
import PackageDescription

// Two Clang targets without a module map of their own: SwiftPM generates one
// for each, under DerivedData, and only the build knows where.
let package = Package(
    name: "LocalKit",
    platforms: [.iOS(.v16)],
    products: [
        .library(name: "LocalHeaders", targets: ["LocalHeaders"]),
        .library(name: "LocalObjCModule", targets: ["LocalObjCModule"]),
    ],
    targets: [
        // A public header directory that is not the default `include`, with
        // a space in its name.
        .target(name: "LocalHeaders", publicHeadersPath: "public headers"),
        // An Objective-C target imported with `@import LocalObjCModule;`.
        .target(name: "LocalObjCModule"),
    ]
)
