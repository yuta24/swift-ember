import Foundation
import Testing
import EmberCore
import EmberDaemon

/// Patches against `examples/MixedApp`, a real Xcode project that mixes
/// Objective-C into the app through a bridging header and depends on a local
/// package whose Swift target imports a C target with its own module map.
///
/// Each case edits one function body and runs the save through the watcher's
/// own pipeline -- `XcodeProject.resolve`, classification, generation, compile
/// and link against the built binary -- stopping before anything is delivered.
/// That is the part that failed: the app's patch could not read its bridging
/// header, and the package's could not find its C module.
///
/// Needs a Debug build for the iOS Simulator of a copy of the example, since
/// each case edits a source file: `EMBER_MIXED_APP_ROOT` names the copy and
/// `EMBER_MIXED_APP_DERIVED_DATA` the DerivedData its build used. Without
/// both it is skipped. `examples/MixedApp/check.sh` makes the copy, builds
/// it, and sets them; the checkout itself is never edited.
@Suite(.serialized, .enabled(if: MixedApp.copy != nil, "run examples/MixedApp/check.sh"))
struct MixedXcodeProjectTests {
    @Test func anAppBodyUsingTheBridgingHeaderCompiles() async throws {
        try await MixedApp.expectCompiles(
            file: "Sources/Greeter.swift",
            replacing: "        counter.increment()\n",
            with: "        counter.increment()\n        counter.increment()\n")
    }

    /// Swift 5 in the app, so the patch needs the `-enable-bare-slash-regex`
    /// Xcode adds without listing it anywhere.
    @Test func anAppBodyWithARegexLiteralCompiles() async throws {
        try await MixedApp.expectCompiles(
            file: "Sources/Greeter.swift",
            replacing: "let text = String(cString: greeting_text())",
            with: "let text = String(cString: greeting_text()).replacing(/[0-9]+/, with: \"#\")")
    }

    @Test func aPackageBodyUsingAClangModuleCompiles() async throws {
        try await MixedApp.expectCompiles(
            file: "CoreKit/Sources/CoreKitSwift/Gauge.swift",
            replacing: "cbase_scaled(3)",
            with: "cbase_scaled(4)")
    }
}

enum MixedApp {
    static var copy: (root: URL, derivedData: String)? {
        let environment = ProcessInfo.processInfo.environment
        guard let root = environment["EMBER_MIXED_APP_ROOT"], !root.isEmpty,
              let derivedData = environment["EMBER_MIXED_APP_DERIVED_DATA"], !derivedData.isEmpty
        else { return nil }
        // Refuse the checkout itself: these tests rewrite its sources.
        let checkout = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("examples/MixedApp").standardizedFileURL.path
        guard URL(fileURLWithPath: root).standardizedFileURL.path != checkout else { return nil }
        return (URL(fileURLWithPath: root, isDirectory: true), derivedData)
    }

    static func expectCompiles(file: String, replacing old: String, with new: String,
                               sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let (root, derivedData) = try #require(copy)
        let sources = [root.appendingPathComponent("Sources").path,
                       root.appendingPathComponent("CoreKit/Sources").path]
        let project = XcodeProject(container: .project(root.appendingPathComponent("MixedApp.xcodeproj").path),
                                   scheme: "MixedApp", derivedDataPath: derivedData)
        let context = try project.resolve(sourceRoots: sources).context

        let work = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ember-mixed-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let server = try IPCServer()
        defer { server.stop() }

        // Delivery is where a simulator would be needed. Recording the image
        // and refusing it stops the save right after a successful link.
        let delivered = Delivered()
        let coordinator = PatchCoordinator(
            context: context, server: server, workDirectory: work,
            deliver: { image in
                delivered.record(image)
                throw EmberError(stage: .transfer, subject: image.lastPathComponent,
                                 reason: "stopped by the test after linking", recovery: .restart)
            })
        try await coordinator.primeBaselines(from: sources.map { URL(fileURLWithPath: $0) })

        let url = root.appendingPathComponent(file)
        let original = try String(contentsOf: url, encoding: .utf8)
        try #require(original.contains(old), "the example no longer contains the text this test edits",
                     sourceLocation: sourceLocation)
        try original.replacingOccurrences(of: old, with: new).write(to: url, atomically: true, encoding: .utf8)
        let outcome = await coordinator.handle(change: url)
        // The copy is this run's alone, but the next case starts from it.
        try original.write(to: url, atomically: true, encoding: .utf8)
        if case .rejected(let error) = outcome, error.reason == "stopped by the test after linking" {
            #expect(delivered.images.count == 1, sourceLocation: sourceLocation)
            return
        }
        Issue.record("expected the patch to compile and link, got: \(outcome)", sourceLocation: sourceLocation)
    }
}

private final class Delivered: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [URL] = []

    func record(_ image: URL) { lock.withLock { recorded.append(image) } }
    var images: [URL] { lock.withLock { recorded } }
}
