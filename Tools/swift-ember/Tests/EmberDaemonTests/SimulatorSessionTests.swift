import Foundation
import Testing
import EmberCore
@testable import EmberCLI
@testable import EmberDaemon

@Test func implicitSimulatorSelectionRecordsTheUDIDAndWarnsWhenAmbiguous() throws {
    let selection = try SimulatorSelection.select(from: Data("""
        {"devices":{"new":[{"udid":"B","state":"Booted"},{"udid":"0","state":"Shutdown"}],
                    "old":[{"udid":"A","state":"Booted"}]}}
        """.utf8))
    #expect(selection.identifier == "A")
    #expect(selection.warning?.contains("Selected A") == true)
    #expect(selection.warning?.contains("--simulator") == true)

    let onlyBooted = try SimulatorSelection.select(from: Data("""
        {"devices":{"new":[{"udid":"B","state":"Booted"},{"udid":"A","state":"Shutdown"}]}}
        """.utf8))
    #expect(onlyBooted.identifier == "B")
    #expect(onlyBooted.warning == nil)

    #expect(throws: EmberError.self) {
        try SimulatorSelection.select(from: Data(#"{"devices":{"new":[]}}"#.utf8))
    }
}

@Test func aSimulatorAppRejectsAnotherOwnerAndCanBeClaimedAfterRelease() throws {
    let simulator = UUID().uuidString
    let bundle = "dev.swift-ember.tests"
    let first = SimulatorOwnership.Owner(pid: 123, emberRoot: "/worktree-a/.ember", log: "/worktree-a/.ember/logs/app.log")
    let second = SimulatorOwnership.Owner(pid: 456, emberRoot: "/worktree-b/.ember", log: "/worktree-b/.ember/logs/app.log")
    do {
        let owner = try SimulatorOwnership.acquire(simulator: simulator, bundle: bundle, owner: first)
        defer { withExtendedLifetime(owner) {} }

        let conflict = try #require(throws: SimulatorOwnership.Conflict.self) {
            try SimulatorOwnership.acquire(simulator: simulator.lowercased(), bundle: bundle, owner: second)
        }
        #expect(conflict.owner?.pid == first.pid)
        #expect(conflict.description.contains(try #require(first.emberRoot)))
        #expect(conflict.description.contains(try #require(first.log)))

        _ = try SimulatorOwnership.acquire(simulator: UUID().uuidString, bundle: bundle, owner: second)
        _ = try SimulatorOwnership.acquire(simulator: simulator, bundle: bundle + ".other", owner: second)
    }
    _ = try SimulatorOwnership.acquire(simulator: simulator, bundle: bundle, owner: second)
}

// MARK: - Delivering into the app container

private func simulatorInbox() throws -> (container: SimulatorContainer, root: URL, inbox: URL) {
    let root = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("ember-simulator-\(UUID().uuidString)")
    let data = root.appendingPathComponent("container", isDirectory: true)
    let container = SimulatorContainer(bundleIdentifier: "dev.swift-ember.tests", dataContainer: data)
    try container.writeSession(port: 1, token: "ABCDEFGH-0000-0000-0000-000000000000",
                               buildIdentity: "identity", buildUUIDs: [])
    let inbox = data.appendingPathComponent("Documents/Patches", isDirectory: true)
    return (container, root, inbox)
}

private func image(_ contents: String, in directory: URL, generation: Int = 1) throws -> URL {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent(String(format: "Patch_%03d.dylib", generation))
    try Data(contents.utf8).write(to: url)
    return url
}

/// A restarted watch numbers its patches from g1 again while the app may be
/// the same process, and dyld returns the image already loaded from a path it
/// has seen. Every delivery needs a path, and a last component, of its own:
/// the runtime finds the loaded image by that component.
@Test func everySimulatorDeliveryGetsANameOfItsOwn() throws {
    let (container, root, inbox) = try simulatorInbox()
    let first = try image("first watch", in: root.appendingPathComponent("watch-1"))
    let second = try image("second watch", in: root.appendingPathComponent("watch-2"))

    let firstDelivered = try container.deliver(first)
    let secondDelivered = try container.deliver(second)

    #expect(firstDelivered.lastPathComponent != secondDelivered.lastPathComponent)
    #expect(firstDelivered.deletingLastPathComponent().standardizedFileURL == inbox.standardizedFileURL)
    for delivered in [firstDelivered, secondDelivered] {
        #expect(delivered.lastPathComponent.hasPrefix("ABCDEFGH-"))
        #expect(delivered.lastPathComponent.hasSuffix("-Patch_001.dylib"))
    }
    #expect(try String(contentsOf: firstDelivered, encoding: .utf8) == "first watch",
            "an image the process may have loaded must not be overwritten")
    #expect(try String(contentsOf: secondDelivered, encoding: .utf8) == "second watch")
}

@Test func theSimulatorInboxKeepsOnlyTheNewestImages() throws {
    let (container, root, inbox) = try simulatorInbox()
    let count = SimulatorContainer.retainedPatchCount + 8
    var delivered: [URL] = []
    for generation in 1...count {
        let source = try image("g\(generation)", in: root.appendingPathComponent("watch"),
                               generation: generation)
        delivered.append(try container.deliver(source))
    }

    let remaining = Set(try FileManager.default.contentsOfDirectory(atPath: inbox.path))
    #expect(remaining.count == SimulatorContainer.retainedPatchCount)
    #expect(remaining == Set(delivered.suffix(SimulatorContainer.retainedPatchCount).map(\.lastPathComponent)))
}
