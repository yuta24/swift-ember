import Foundation

/// Reaches the Objective-C class through the bridging header, which a patch
/// can only read with the target's header maps, HEADER_SEARCH_PATHS,
/// USER_HEADER_SEARCH_PATHS and GCC_PREPROCESSOR_DEFINITIONS.
final class Greeter {
    func greeting() -> String {
        let counter = LegacyCounter()
        counter.increment()
        let text = String(cString: greeting_text())
        return "\(text) count=\(counter.value) flavor=\(PROBE_FLAVOR_VALUE) limit=\(probe_limit())"
    }
}
