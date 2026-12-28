import Foundation

/// Reaches package headers only through the bridging header: a remote
/// package's public header, a local package's public header, and an
/// Objective-C package module imported with `@import` from an app header.
final class Summary {
    func text() -> String {
        let model = AppModel()
        return "total=\(model.total()) local=\(local_package_value()) remote=\(remote_package_value())"
    }
}
