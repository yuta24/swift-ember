import Foundation
import Testing
import EmberCore
@testable import EmberDaemon

/// The callee lives in another file, so only the coordinator, which sees every
/// watched source, can find its `#function` default. The excluded case checks
/// that the running build's text is used, as the SwiftUI boundary check does.
@Test(arguments: [false, true])
func aCallLeavingAnotherFilesFunctionDefaultToThePatchIsRefused(excluded: Bool) async throws {
    let root = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("ember-magic-default-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let subject = root.appendingPathComponent("Screen.swift")
    let baseline = """
        struct Screen {
            func render() -> Int {
                1
            }
        }
        """
    try baseline.write(to: subject, atomically: true, encoding: .utf8)
    let logging = root.appendingPathComponent("Log.swift")
    try """
        enum Log {
            static func debug(_ message: String, function: String = #function) {}
        }
        """.write(to: logging, atomically: true, encoding: .utf8)

    let server = try IPCServer()
    _ = try await server.start()
    let context = BuildContext(
        moduleName: "App", swiftCompilerPath: "/usr/bin/true", swiftCompilerVersion: "t",
        targetTriple: "arm64-apple-macosx26.0", sdkPath: "/", sdkName: "macosx",
        appBinaryPath: root.appendingPathComponent("app").path,
        moduleSearchPaths: [root.path], extraCompilerFlags: [],
        sourceRoots: [root.path], bundleIdentifier: "dev.swift-ember.tests",
        excludedSourcePaths: excluded ? [logging.path] : [])
    let coordinator = PatchCoordinator(
        context: context, server: server, workDirectory: root.appendingPathComponent("p"),
        inventory: ModuleInventory(keys: ["App": 20]))
    let snapshot = try await BuildSourceManifest(context: context).snapshot()
    await coordinator.primeBaselines(from: snapshot)

    if excluded {
        // An ignored edit does not change the running build's default.
        try "enum Log { static func debug(_ message: String) {} }"
            .write(to: logging, atomically: true, encoding: .utf8)
    }

    try baseline.replacingOccurrences(of: "        1\n", with: "        Log.debug(\"rendering\")\n        return 2\n")
        .write(to: subject, atomically: true, encoding: .utf8)

    guard case .rejected(let error) = await coordinator.handle(change: subject) else {
        Issue.record("a call expanding #function inside the patch was accepted")
        return
    }
    #expect(error.stage == .classify)
    // Passing the argument is the fix, so the process is fine as it is.
    #expect(error.recovery == .editAndRetry)
    #expect(error.reason.hasSuffix("or rebuild."))
    #expect(error.reason.contains("debug(_:function:)"))
    #expect(error.reason.contains("`function:`"))
    #expect(error.reason.contains("#function"))
}

@Test func passingTheArgumentExplicitlyIsNotThisRefusal() async throws {
    let root = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("ember-magic-default-ok-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let subject = root.appendingPathComponent("Screen.swift")
    let baseline = "struct Screen {\n    func render() -> Int {\n        1\n    }\n}\n"
    try baseline.write(to: subject, atomically: true, encoding: .utf8)
    try "enum Log { static func debug(_ m: String, function: String = #function) {} }"
        .write(to: root.appendingPathComponent("Log.swift"), atomically: true, encoding: .utf8)

    let server = try IPCServer()
    _ = try await server.start()
    let context = BuildContext(
        moduleName: "App", swiftCompilerPath: "/usr/bin/true", swiftCompilerVersion: "t",
        targetTriple: "arm64-apple-macosx26.0", sdkPath: "/", sdkName: "macosx",
        appBinaryPath: root.appendingPathComponent("app").path,
        moduleSearchPaths: [root.path], extraCompilerFlags: [],
        sourceRoots: [root.path], bundleIdentifier: "dev.swift-ember.tests")
    let coordinator = PatchCoordinator(
        context: context, server: server, workDirectory: root.appendingPathComponent("p"),
        inventory: ModuleInventory(keys: ["App": 20]))
    await coordinator.primeBaselines(from: try await BuildSourceManifest(context: context).snapshot())

    try baseline.replacingOccurrences(
        of: "        1\n", with: "        Log.debug(\"r\", function: \"render()\")\n        return 2\n")
        .write(to: subject, atomically: true, encoding: .utf8)

    // Later stages fail against this fake toolchain; only this check matters.
    if case .rejected(let error) = await coordinator.handle(change: subject) {
        #expect(!error.reason.contains("#function"), "\(error.reason)")
    }
}
