// swift-tools-version: 5.9
import PackageDescription

// Referenced by the project as a remote package. check.sh turns a copy of this
// directory into a git repository and points the project at it with a
// file:// URL, so resolving it needs no network.
let package = Package(
    name: "RemoteKit",
    platforms: [.iOS(.v16)],
    products: [.library(name: "RemoteHeaders", targets: ["RemoteHeaders"])],
    targets: [.target(name: "RemoteHeaders")]
)
