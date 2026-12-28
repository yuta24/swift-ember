import Foundation

/// Stands in for the real compiler and records every call, so a test can
/// count how many compiles a save took and read their arguments.
final class CompilerRecorder: @unchecked Sendable {
    let directory: URL
    let path: String
    private let log: URL

    init(wrapping compiler: String) throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ember-recorder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        log = directory.appendingPathComponent("calls.txt")
        let script = directory.appendingPathComponent("swiftc")
        try """
            #!/bin/sh
            printf '%s\\n' "$*" >> '\(log.path)'
            exec '\(compiler)' "$@"
            """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        // Package manifests are read with the `swift` beside the compiler.
        try FileManager.default.createSymbolicLink(
            at: directory.appendingPathComponent("swift"),
            withDestinationURL: URL(fileURLWithPath: compiler).deletingLastPathComponent().appendingPathComponent("swift"))
        path = script.path
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    /// The compiles since the last time this was asked, links left out.
    func takeCompiles() -> [String] {
        let calls = (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
        try? FileManager.default.removeItem(at: log)
        return calls.filter { !$0.contains(" -emit-library ") }
    }
}
