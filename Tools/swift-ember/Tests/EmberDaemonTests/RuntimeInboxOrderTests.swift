import Foundation
import Testing
@testable import EmberDaemon

/// `Ember.loadPendingPatches()` loads the inbox in delivery order. Two images
/// that replace the same declaration both stay loaded and the later one wins,
/// so an older image loaded last would put the older body back.
///
/// The runtime has no test target of its own, so this compiles its sources
/// with a small entry point that prints the order `pendingImageOrder` picks.
@Suite(.serialized)
struct RuntimeInboxOrderTests {
    @Test
    func unrelatedNamesLoadInTheOrderTheyWereDelivered() async throws {
        // The daemon's names start with a token and a UUID, which sort in no
        // particular order.
        let names = [
            "ffffffff-8A1F0C3E-0D7B-4E59-9B44-2D7A0E6C1F10-Patch_001.dylib",
            "00000000-1C2B3A4D-5E6F-4A8B-9C0D-E1F2A3B4C5D6-Patch_002.dylib",
            "77777777-F0E1D2C3-B4A5-4968-8776-655443322110-Patch_003.dylib",
        ]
        let order = try await inboxOrder(names.enumerated().map { ($1, Double($0)) })
        #expect(order == names)
    }

    @Test
    func handPlacedImagesCopiedInTurnLoadInGenerationOrder() async throws {
        // examples/CounterApp/patch.sh copies Patch_NNN.dylib one after another.
        let names = ["Patch_001.dylib", "Patch_002.dylib", "Patch_010.dylib"]
        let order = try await inboxOrder(names.enumerated().map { ($1, Double($0)) })
        #expect(order == names)
    }

    @Test
    func imagesWithTheSameDateFallBackToTheirNames() async throws {
        let order = try await inboxOrder([
            ("Patch_010.dylib", 0), ("Patch_002.dylib", 0), ("Patch_001.dylib", 0), ("notes.txt", 0),
        ])
        #expect(order == ["Patch_001.dylib", "Patch_002.dylib", "Patch_010.dylib"])
    }
}

/// Writes each file with its modification date `offset` seconds after a
/// fixed instant, in the order given, and returns the names in load order.
private func inboxOrder(_ files: [(name: String, offset: Double)]) async throws -> [String] {
    let tool = try await RuntimeOrderTool.shared.path()
    let manager = FileManager.default
    let inbox = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try manager.createDirectory(at: inbox, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: inbox) }
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    for file in files {
        let url = inbox.appendingPathComponent(file.name)
        try Data(file.name.utf8).write(to: url)
        try manager.setAttributes([.modificationDate: start.addingTimeInterval(file.offset)], ofItemAtPath: url.path)
    }
    let result = try await awaitBlocking {
        try Subprocess.runSeparated(tool.path, arguments: [inbox.path])
    }
    try #require(result.exitCode == 0, "\(result.standardError)")
    return result.standardOutput.split(separator: "\n").map(String.init)
}

/// Compiles the runtime once for the suite.
private actor RuntimeOrderTool {
    static let shared = RuntimeOrderTool()
    private var built: URL?

    func path() async throws -> URL {
        if let built { return built }
        let repository = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { directory, _ in
            directory.deletingLastPathComponent()
        }
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let sources = try manager.contentsOfDirectory(
            at: repository.appendingPathComponent("runtime/Sources"), includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "swift" }.map(\.path).sorted()
        let main = directory.appendingPathComponent("main.swift")
        try Data("""
            import Foundation
            let inbox = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            let contents = try FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)
            for url in Ember.pendingImageOrder(contents) { print(url.lastPathComponent) }
            """.utf8).write(to: main)
        let tool = directory.appendingPathComponent("order")
        // One frontend process (-wmo) rather than the driver's parallel
        // batch jobs, so this adds one core's worth of work to a suite that
        // already runs beside compilers on a three-core CI runner.
        let arguments = ["swiftc", "-swift-version", "6", "-module-name", "EmberRuntime", "-D", "EMBER_ENABLED",
                         "-wmo", "-o", tool.path] + sources + [main.path]
        let result = try await awaitBlocking {
            try Subprocess.runSeparated("/usr/bin/xcrun", arguments: arguments)
        }
        try #require(result.exitCode == 0, "swiftc: \(result.standardError)")
        built = tool
        return tool
    }
}
