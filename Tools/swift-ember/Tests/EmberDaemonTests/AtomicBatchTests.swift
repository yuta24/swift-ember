import Foundation
import Testing
import EmberCore
@testable import EmberDaemon

private struct AtomicHarness {
    let coordinator: PatchCoordinator
    let runtime: FakeRuntime
    let server: IPCServer
    let root: URL
    let subjects: [URL]

    func stop() {
        runtime.disconnect()
        server.stop()
        try? FileManager.default.removeItem(at: root)
    }
}

private final class DeliverySequence: @unchecked Sendable {
    private let lock = NSLock()
    private var remainingFailures: Int
    private let image: URL

    init(image: URL, failures: Int) {
        self.image = image
        self.remainingFailures = failures
    }

    func deliver() throws -> URL {
        try lock.withLock {
            if remainingFailures > 0 {
                remainingFailures -= 1
                throw EmberError(stage: .transfer, subject: image.lastPathComponent,
                                 reason: "injected transfer failure", recovery: .editAndRetry)
            }
            return image
        }
    }
}

private final class PoisonThenLoadSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var replies = 0

    func answer(_ request: LoadPatchRequest) -> LoadPatchResult {
        lock.withLock {
            replies += 1
            if replies == 1 {
                return .failed(stage: .register, message: "injected uncertain load")
            }
            return .loaded(generation: request.generation, durationMs: 1,
                           registered: request.declarations.count, refreshed: nil)
        }
    }
}

private func atomicHarness(
    sources: [String], deliveryFailures: Int = 0,
    module: String = "Fixture", patchable: Bool = true
) async throws -> AtomicHarness {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("ember-atomic-batch-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let subjects = try sources.enumerated().map { offset, source in
        let url = root.appendingPathComponent("Source\(offset + 1).swift")
        try source.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
    let image = root.appendingPathComponent("Patch.dylib")
    try Data().write(to: image)
    let deliveries = DeliverySequence(image: image, failures: deliveryFailures)

    let server = try IPCServer()
    let port = try await server.start()
    let context = BuildContext(
        moduleName: "Fixture", swiftCompilerPath: "/usr/bin/true",
        swiftCompilerVersion: "test", targetTriple: "arm64-apple-macosx26.0",
        sdkPath: "/", sdkName: "macosx",
        appBinaryPath: root.appendingPathComponent("app").path,
        moduleSearchPaths: [root.path], extraCompilerFlags: [],
        sourceRoots: [root.path], bundleIdentifier: "dev.swift-ember.atomic-tests",
        sourceModules: module == "Fixture" ? [:] : [root.path: module])
    let coordinator = PatchCoordinator(
        context: context, server: server,
        workDirectory: root.appendingPathComponent("patches"),
        deliver: { _ in try deliveries.deliver() },
        inventory: ModuleInventory(keys: patchable ? [module: sources.count] : [:]))
    try await coordinator.primeBaselines(from: [root])

    let runtime = FakeRuntime(port: port)
    #expect(await runtime.connect(), "the fake runtime never connected")
    try runtime.send(type: "hello", payload: Hello(
        token: server.token, buildIdentity: context.identity,
        moduleName: "Fixture", processId: 1,
        loadedGenerations: [], buildMatchesProcess: true))
    try await eventually { server.currentSession != nil }
    #expect(server.currentSession != nil, "the handshake never completed")
    runtime.responder = { envelope in
        guard envelope.type == "loadPatch",
              let request = try? envelope.decode(LoadPatchRequest.self) else { return nil }
        let result = LoadPatchResult.loaded(
            generation: request.generation, durationMs: 1,
            registered: request.declarations.count, refreshed: nil)
        return ("loadResult", try! JSONEncoder().encode(result))
    }
    return AtomicHarness(coordinator: coordinator, runtime: runtime, server: server,
                         root: root, subjects: subjects)
}

@Test func aFailedMultiFileTransactionRetainsUnsavedSiblingsForRetry() async throws {
    let baselines = [
        #"func subject() -> String { "old" }"#,
        #"func existing() -> String { "existing" }"#,
    ]
    let harness = try await atomicHarness(sources: baselines, deliveryFailures: 1)
    defer { harness.stop() }
    try #"func subject() -> String { helper() + "first" }"#
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    try (baselines[1] + "\nfunc helper() -> String { \"new\" }\n")
        .write(to: harness.subjects[1], atomically: true, encoding: .utf8)

    guard case .rejected(let firstError) =
        await harness.coordinator.handle(changes: harness.subjects) else {
        Issue.record("the injected transfer failure did not reject the transaction")
        return
    }
    #expect(firstError.stage == .transfer)

    // The helper's watcher event was consumed by the failed attempt. Saving
    // only its caller must retry the same transaction with that helper still
    // present instead of compiling an incomplete single-file patch.
    try #"func subject() -> String { helper() + "second" }"#
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .applied(let generation, _, let carried, _, _, _, _, _) =
        await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the failed transaction lost its unsaved helper")
        return
    }
    #expect(generation == 1)
    #expect(carried == ["helper()"])
    #expect(loadRequests(harness.runtime).count == 1)
}

@Test func revertingTheLastObservableMemberPreservesItsPendingCarry() async throws {
    let baselines = [
        #"func subject() -> String { "old" }"#,
        #"func existing() -> String { "existing" }"#,
    ]
    let harness = try await atomicHarness(sources: baselines, deliveryFailures: 1)
    defer { harness.stop() }
    try #"func subject() -> String { helper() }"#
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    try (baselines[1] + "\nfunc helper() -> String { \"new\" }\n")
        .write(to: harness.subjects[1], atomically: true, encoding: .utf8)
    guard case .rejected = await harness.coordinator.handle(changes: harness.subjects) else {
        Issue.record("the injected failure did not retain the transaction")
        return
    }

    // Reverting the caller removes the transaction's last replacement, but
    // the helper remains changed on disk and must return to the carry pool.
    try baselines[0].write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .ignored = await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the caller revert should leave only a pending carry")
        return
    }

    try #"func subject() -> String { helper() + "retried" }"#
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .applied(_, let declarations, let carried, _, _, _, _, _) =
        await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the caller retry lost the helper whose event was already consumed")
        return
    }
    #expect(declarations == ["subject()"])
    #expect(carried == ["helper()"])
}

@Test func anUnrelatedRefusalDoesNotDiscardATouchedPendingTransaction() async throws {
    let baselines = [
        #"func first() -> String { "old-first" }"#,
        #"func second() -> String { "old-second" }"#,
        #"struct Unsafe { func value() -> Int { 1 } }"#,
    ]
    let harness = try await atomicHarness(sources: baselines, deliveryFailures: 1)
    defer { harness.stop() }
    try baselines[0].replacingOccurrences(of: "old-first", with: "pending-first")
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    try baselines[1].replacingOccurrences(of: "old-second", with: "pending-second")
        .write(to: harness.subjects[1], atomically: true, encoding: .utf8)
    guard case .rejected = await harness.coordinator.handle(
        changes: Array(harness.subjects.prefix(2))) else {
        Issue.record("the injected failure did not retain the two-file transaction")
        return
    }

    // The next poll refreshes one transaction member but is refused because
    // of a different file. That file must not invalidate the retained unit.
    try baselines[0].replacingOccurrences(of: "old-first", with: "latest-first")
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    try #"struct Unsafe { var stored = 1; func value() -> Int { 2 } }"#
        .write(to: harness.subjects[2], atomically: true, encoding: .utf8)
    guard case .rejected(let refusal) = await harness.coordinator.handle(
        changes: [harness.subjects[0], harness.subjects[2]]) else {
        Issue.record("the unsafe file did not refuse the watcher poll")
        return
    }
    #expect(refusal.stage == .classify)

    // A sibling event must not apply the retained prefix while its blocker is
    // still unsafe. The event is folded into the transaction for the eventual
    // retry instead of being consumed.
    guard case .rejected(let blocked) =
        await harness.coordinator.handle(change: harness.subjects[1]) else {
        Issue.record("the pending transaction escaped its unresolved blocker")
        return
    }
    #expect(blocked.stage == .classify)
    #expect(loadRequests(harness.runtime).isEmpty)

    // Safely observing the blocker again should release and retry the complete
    // transaction without requiring another save of either retained file.
    try baselines[2].write(to: harness.subjects[2], atomically: true, encoding: .utf8)
    guard case .applied(_, let declarations, _, _, _, _, _, _) =
        await harness.coordinator.handle(change: harness.subjects[2]) else {
        Issue.record("the safe blocker event did not release the retained transaction")
        return
    }
    #expect(declarations == ["first()", "second()"])

    let generated = try FileManager.default.contentsOfDirectory(
        at: harness.root.appendingPathComponent("patches"),
        includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent.hasPrefix("Patch_001") && $0.pathExtension == "swift" }
    let generatedSources = try generated.map { try String(contentsOf: $0, encoding: .utf8) }
    #expect(generatedSources.contains { $0.contains("latest-first") })
    #expect(!generatedSources.contains { $0.contains("pending-first") })
}

@Test func aSafeCarrySurvivesWhenItsPendingTransactionBecomesUnsafe() async throws {
    let baselines = [
        #"struct Unsafe { func value() -> Int { 1 } }"#,
        #"func existing() -> String { "existing" }"#,
        #"func subject() -> String { "old" }"#,
    ]
    let harness = try await atomicHarness(sources: baselines, deliveryFailures: 1)
    defer { harness.stop() }
    try #"struct Unsafe { func value() -> Int { 2 } }"#
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    try (baselines[1] + "\nfunc helper() -> String { \"first\" }\n")
        .write(to: harness.subjects[1], atomically: true, encoding: .utf8)
    guard case .rejected = await harness.coordinator.handle(
        changes: Array(harness.subjects.prefix(2))) else {
        Issue.record("the injected failure did not retain the transaction")
        return
    }

    // Unsafe invalidates the old transaction, while the helper's newly read
    // snapshot remains a valid carry that must wait for Unsafe to be fixed.
    try #"struct Unsafe { var stored = 1; func value() -> Int { 3 } }"#
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    try (baselines[1] + "\nfunc helper() -> String { \"latest\" }\n")
        .write(to: harness.subjects[1], atomically: true, encoding: .utf8)
    guard case .rejected = await harness.coordinator.handle(
        changes: Array(harness.subjects.prefix(2))) else {
        Issue.record("the unsafe transaction member was not refused")
        return
    }

    try baselines[0].write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .ignored = await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("fixing the carry's blocker should leave it pending")
        return
    }
    try #"func subject() -> String { helper() }"#
        .write(to: harness.subjects[2], atomically: true, encoding: .utf8)
    guard case .applied(_, _, let carried, _, _, _, _, _) =
        await harness.coordinator.handle(change: harness.subjects[2]) else {
        Issue.record("the safe carry was lost with its invalidated transaction")
        return
    }
    #expect(carried == ["helper()"])
    let generated = try String(contentsOf:
        harness.root.appendingPathComponent("patches/Patch_001_001.swift"),
        encoding: .utf8)
    let secondGenerated = try String(contentsOf:
        harness.root.appendingPathComponent("patches/Patch_001_002.swift"),
        encoding: .utf8)
    #expect(generated.contains("latest") || secondGenerated.contains("latest"))
    #expect(!generated.contains("first") && !secondGenerated.contains("first"))
}

@Test func aLaterSaveJoinsTheFailedTargetUnit() async throws {
    let baselines = [
        #"func subject() -> String { "old" }"#,
        #"func existing() -> String { "existing" }"#,
        #"func independent() -> String { "old-independent" }"#,
    ]
    let harness = try await atomicHarness(sources: baselines, deliveryFailures: 1)
    defer { harness.stop() }
    try #"func subject() -> String { helper() }"#
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    try (baselines[1] + "\nfunc helper() -> String { \"new\" }\n")
        .write(to: harness.subjects[1], atomically: true, encoding: .utf8)
    guard case .rejected = await harness.coordinator.handle(
        changes: [harness.subjects[0], harness.subjects[1]]) else {
        Issue.record("the injected failure did not leave a transaction to retry")
        return
    }

    try baselines[2].replacingOccurrences(of: "old-independent", with: "new-independent")
        .write(to: harness.subjects[2], atomically: true, encoding: .utf8)
    guard case .applied(let generation, let declarations, let carried, _, _, _, _, _) =
        await harness.coordinator.handle(change: harness.subjects[2]) else {
        Issue.record("the later save did not retry the deferred target")
        return
    }
    #expect(generation == 1)
    #expect(declarations == ["subject()", "independent()"])
    #expect(carried == ["helper()"])

    // A target is one conservative retry unit. The successful retry commits
    // every deferred file, so touching an already-applied member is a no-op.
    guard case .ignored = await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the successful target retry left an applied file deferred")
        return
    }
}

@Test func failedSavesInOneModuleMergeIntoOneDeferredTarget() async throws {
    let baselines = [
        #"func first() -> String { "old-first" }"#,
        #"func second() -> String { "old-second" }"#,
        #"func third() -> String { "old-third" }"#,
        #"func fourth() -> String { "old-fourth" }"#,
    ]
    let harness = try await atomicHarness(sources: baselines, deliveryFailures: 2)
    defer { harness.stop() }

    for index in 0...1 {
        try baselines[index].replacingOccurrences(of: "old-", with: "new-")
            .write(to: harness.subjects[index], atomically: true, encoding: .utf8)
    }
    guard case .rejected = await harness.coordinator.handle(
        changes: Array(harness.subjects[0...1])) else {
        Issue.record("the first injected failure was not retained")
        return
    }

    for index in 2...3 {
        try baselines[index].replacingOccurrences(of: "old-", with: "new-")
            .write(to: harness.subjects[index], atomically: true, encoding: .utf8)
    }
    guard case .rejected = await harness.coordinator.handle(
        changes: Array(harness.subjects[2...3])) else {
        Issue.record("the second injected failure was not retained")
        return
    }

    let revisedThird = try String(contentsOf: harness.subjects[2], encoding: .utf8)
        .replacingOccurrences(of: "new-third", with: "retried-third")
    try revisedThird.write(to: harness.subjects[2], atomically: true, encoding: .utf8)
    guard case .applied(let generation, let declarations, _, _, _, _, _, _) =
        await harness.coordinator.handle(change: harness.subjects[2]) else {
        Issue.record("the merged target did not retry")
        return
    }
    #expect(generation == 1)
    #expect(declarations == ["first()", "second()", "third()", "fourth()"])

    guard case .ignored = await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the merged retry did not commit every deferred file")
        return
    }
}

@Test func aLaterHelperRetriesEveryCandidateInItsCompilerContext() async throws {
    let baselines = [
        #"func first() -> String { "old-first" }"#,
        #"func second() -> String { "old-second" }"#,
        #"func existing() -> String { "existing" }"#,
    ]
    let harness = try await atomicHarness(sources: baselines, deliveryFailures: 2)
    defer { harness.stop() }

    try #"func first() -> String { helper() }"#
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .rejected = await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the first caller was not retained")
        return
    }
    try #"func second() -> String { helper() }"#
        .write(to: harness.subjects[1], atomically: true, encoding: .utf8)
    guard case .rejected = await harness.coordinator.handle(change: harness.subjects[1]) else {
        Issue.record("the second caller was not retained")
        return
    }

    try (baselines[2] + "\nfunc helper() -> String { \"new\" }\n")
        .write(to: harness.subjects[2], atomically: true, encoding: .utf8)
    guard case .applied(let generation, let declarations, let carried, _, _, _, _, _) =
        await harness.coordinator.handle(change: harness.subjects[2]) else {
        Issue.record("the helper event did not retry the complete target")
        return
    }
    #expect(generation == 1)
    #expect(declarations == ["first()", "second()"])
    #expect(carried == ["helper()"])
}

@Test func anEditWhileUncertainUsesTheLatestDiskContents() async throws {
    let baselines = [
        #"func subject() -> String { "old" }"#,
        #"func sibling() -> String { "old-sibling" }"#,
    ]
    let harness = try await atomicHarness(sources: baselines)
    defer { harness.stop() }
    let replies = PoisonThenLoadSequence()
    harness.runtime.responder = { envelope in
        guard envelope.type == "loadPatch",
              let request = try? envelope.decode(LoadPatchRequest.self) else { return nil }
        return ("loadResult", try! JSONEncoder().encode(replies.answer(request)))
    }

    try #"func subject() -> String { "first-version" }"#
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    try #"func sibling() -> String { "new-sibling" }"#
        .write(to: harness.subjects[1], atomically: true, encoding: .utf8)
    guard case .rejected = await harness.coordinator.handle(changes: harness.subjects) else {
        Issue.record("the uncertain load was not reported")
        return
    }

    try #"func subject() -> String { "second-version" }"#
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .sessionUncertain =
        await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the poisoned session accepted another patch")
        return
    }

    await harness.coordinator.sessionDidConnect(processId: 2)
    guard case .applied = await harness.coordinator.handle(change: harness.subjects[1]) else {
        Issue.record("the retained transaction did not retry after relaunch")
        return
    }

    let generated = try FileManager.default.contentsOfDirectory(
        at: harness.root.appendingPathComponent("patches"),
        includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent.hasPrefix("Patch_001") && $0.pathExtension == "swift" }
    let generatedSources = try generated.map { try String(contentsOf: $0, encoding: .utf8) }
    #expect(generatedSources.contains { $0.contains("second-version") })
    #expect(!generatedSources.contains { $0.contains("first-version") })
}

private func loadRequests(_ runtime: FakeRuntime) -> [LoadPatchRequest] {
    runtime.envelopes().compactMap { envelope in
        guard envelope.type == "loadPatch" else { return nil }
        return try? envelope.decode(LoadPatchRequest.self)
    }
}

@Test func twoChangedFilesLoadAsOneGeneration() async throws {
    let baselines = [
        #"struct A { func value() -> String { "old-a" } }"#,
        #"struct B { func value() -> String { "old-b" } }"#,
    ]
    let harness = try await atomicHarness(sources: baselines)
    defer { harness.stop() }
    try baselines[0].replacingOccurrences(of: "old-a", with: "new-a")
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    try baselines[1].replacingOccurrences(of: "old-b", with: "new-b")
        .write(to: harness.subjects[1], atomically: true, encoding: .utf8)

    guard case .applied(let generation, let declarations, _, _, _, _, _, _) =
        await harness.coordinator.handle(changes: harness.subjects) else {
        Issue.record("the batch was not applied")
        return
    }
    #expect(generation == 1)
    #expect(declarations == ["A.value()", "B.value()"])
    let requests = loadRequests(harness.runtime)
    #expect(requests.count == 1)
    #expect(requests.first?.generation == 1)
    #expect(requests.first?.declarations == declarations)
}

@Test func oneUnsafeFilePreventsEveryFileInTheBatchFromLoading() async throws {
    let baselines = [
        #"struct A { func value() -> String { "old-a" } }"#,
        #"struct B { func value() -> String { "old-b" } }"#,
    ]
    let harness = try await atomicHarness(sources: baselines)
    defer { harness.stop() }
    try baselines[0].replacingOccurrences(of: "old-a", with: "new-a")
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    try #"struct B { var stored = 1; func value() -> String { "new-b" } }"#
        .write(to: harness.subjects[1], atomically: true, encoding: .utf8)

    guard case .rejected(let error) =
        await harness.coordinator.handle(changes: harness.subjects) else {
        Issue.record("the unsafe batch was not rejected")
        return
    }
    #expect(error.stage == .classify)
    #expect(loadRequests(harness.runtime).isEmpty,
            "a safe prefix of the batch reached the process")

    // Fixing the unsafe file leaves A's edit pending. Its first successful
    // load is still generation one, proving no baseline or generation was
    // committed for the rejected batch.
    try baselines[1].write(to: harness.subjects[1], atomically: true, encoding: .utf8)
    guard case .applied(let generation, _, _, _, _, _, _, _) =
        await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the safe edit was absorbed by the rejected batch")
        return
    }
    #expect(generation == 1)
}

@Test func anUnrelatedSaveCannotApplyTheSafePrefixOfAStillRefusedBatch() async throws {
    let baselines = [
        #"struct A { func value() -> String { "old-a" } }"#,
        #"struct B { func value() -> String { "old-b" } }"#,
        #"struct C { func value() -> String { "old-c" } }"#,
    ]
    let harness = try await atomicHarness(sources: baselines)
    defer { harness.stop() }
    try baselines[0].replacingOccurrences(of: "old-a", with: "new-a")
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    try #"struct B { var stored = 1; func value() -> String { "new-b" } }"#
        .write(to: harness.subjects[1], atomically: true, encoding: .utf8)
    guard case .rejected = await harness.coordinator.handle(
        changes: [harness.subjects[0], harness.subjects[1]]) else {
        Issue.record("the unsafe batch was not rejected")
        return
    }

    // B is deliberately still unsafe. The simpler target-wide retry model
    // prevents a later save in the same target from bypassing that blocker.
    try baselines[2].replacingOccurrences(of: "old-c", with: "new-c")
        .write(to: harness.subjects[2], atomically: true, encoding: .utf8)
    guard case .rejected = await harness.coordinator.handle(change: harness.subjects[2]) else {
        Issue.record("the later save bypassed the target's unresolved blocker")
        return
    }
    #expect(loadRequests(harness.runtime).isEmpty)

    // Observing the blocker become safe retries every deferred body edit.
    try baselines[1].write(to: harness.subjects[1], atomically: true, encoding: .utf8)
    guard case .applied(_, let declarations, _, _, _, _, _, _) =
        await harness.coordinator.handle(change: harness.subjects[1]) else {
        Issue.record("fixing the blocker did not retry the deferred target")
        return
    }
    #expect(declarations == ["A.value()", "C.value()"])
    #expect(loadRequests(harness.runtime).count == 1)
}

@Test func aSafeAdditionFromARefusedBatchRemainsAvailableForRetry() async throws {
    let baselines = [
        #"func subject() -> String { "old" }"#,
        #"func existing() -> String { "existing" }"#,
        #"struct Unsafe { func value() -> Int { 1 } }"#,
    ]
    let harness = try await atomicHarness(sources: baselines)
    defer { harness.stop() }
    try (baselines[1] + "\nfunc helper() -> String { \"new\" }\n")
        .write(to: harness.subjects[1], atomically: true, encoding: .utf8)
    try #"struct Unsafe { var stored = 1; func value() -> Int { 2 } }"#
        .write(to: harness.subjects[2], atomically: true, encoding: .utf8)

    guard case .rejected = await harness.coordinator.handle(
        changes: [harness.subjects[1], harness.subjects[2]]) else {
        Issue.record("the unsafe batch was not rejected")
        return
    }

    // The watcher consumed both save events. Fixing only the unsafe file must
    // not lose the safe helper whose file will not emit another event.
    try baselines[2].write(to: harness.subjects[2], atomically: true, encoding: .utf8)
    guard case .ignored = await harness.coordinator.handle(change: harness.subjects[2]) else {
        Issue.record("fixing the unsafe file should leave the helper waiting for a caller")
        return
    }
    try #"func subject() -> String { helper() }"#
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)

    guard case .applied(_, _, let carried, _, _, _, _, _) =
        await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the next independent patch did not load")
        return
    }
    #expect(carried == ["helper()"])
}

@Test func aCarryCannotEscapeARefusedBatchBeforeItsBlockerIsFixed() async throws {
    let baselines = [
        #"func subject() -> String { "old" }"#,
        #"func existing() -> String { "existing" }"#,
        #"struct Unsafe { func value() -> Int { 1 } }"#,
    ]
    let harness = try await atomicHarness(sources: baselines)
    defer { harness.stop() }
    try (baselines[1] + "\nfunc helper() -> String { \"new\" }\n")
        .write(to: harness.subjects[1], atomically: true, encoding: .utf8)
    try #"struct Unsafe { var stored = 1; func value() -> Int { 2 } }"#
        .write(to: harness.subjects[2], atomically: true, encoding: .utf8)
    guard case .rejected = await harness.coordinator.handle(
        changes: [harness.subjects[1], harness.subjects[2]]) else {
        Issue.record("the unsafe batch was not rejected")
        return
    }

    // The blocker is deliberately unchanged. A later body edit in the same
    // target cannot bypass it or consume the helper by itself.
    try #"func subject() -> String { "independent" }"#
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .rejected = await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the body edit bypassed the target's unresolved blocker")
        return
    }
    #expect(loadRequests(harness.runtime).isEmpty)

    try baselines[2].write(to: harness.subjects[2], atomically: true, encoding: .utf8)
    guard case .applied(_, let declarations, let carried, _, _, _, _, _) =
        await harness.coordinator.handle(change: harness.subjects[2]) else {
        Issue.record("fixing the blocker did not retry the complete target")
        return
    }
    #expect(declarations == ["subject()"])
    #expect(carried == ["helper()"])
}

@Test func observingARevertedAdditionRemovesItFromTheDeferredTarget() async throws {
    let baselines = [
        #"func subject() -> String { "old" }"#,
        #"func existing() -> String { "existing" }"#,
        #"struct Unsafe { func value() -> Int { 1 } }"#,
    ]
    let harness = try await atomicHarness(sources: baselines)
    defer { harness.stop() }
    try (baselines[1] + "\nfunc helper() -> String { \"new\" }\n")
        .write(to: harness.subjects[1], atomically: true, encoding: .utf8)
    try #"struct Unsafe { var stored = 1; func value() -> Int { 2 } }"#
        .write(to: harness.subjects[2], atomically: true, encoding: .utf8)
    guard case .rejected = await harness.coordinator.handle(
        changes: [harness.subjects[1], harness.subjects[2]]) else {
        Issue.record("the unsafe batch was not rejected")
        return
    }

    try baselines[1].write(to: harness.subjects[1], atomically: true, encoding: .utf8)
    try baselines[2].write(to: harness.subjects[2], atomically: true, encoding: .utf8)
    // Both reverts complete the return to the app's content, so the poll
    // answers `unchanged` for both files rather than clearing the deferred
    // target in silence.
    guard case .unchanged(let urls) = await harness.coordinator.handle(
        changes: [harness.subjects[1], harness.subjects[2]]) else {
        Issue.record("the observed reverts should clear the deferred target")
        return
    }
    #expect(urls == [harness.subjects[1], harness.subjects[2]])
    try #"func subject() -> String { "new" }"#
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .applied(_, _, let carried, _, _, _, _, _) =
        await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the independent patch did not load")
        return
    }
    #expect(carried.isEmpty)
}

@Test func anUnreadableFileRejectsTheCompleteBatch() async throws {
    let baselines = [
        #"struct A { func value() -> String { "old-a" } }"#,
        #"struct B { func value() -> String { "old-b" } }"#,
    ]
    let harness = try await atomicHarness(sources: baselines)
    defer { harness.stop() }
    try baselines[0].replacingOccurrences(of: "old-a", with: "new-a")
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    try FileManager.default.removeItem(at: harness.subjects[1])

    guard case .rejected(let error) =
        await harness.coordinator.handle(changes: harness.subjects) else {
        Issue.record("the incomplete batch was not rejected")
        return
    }
    #expect(error.stage == .watch)
    #expect(error.recovery == .editAndRetry)
    #expect(loadRequests(harness.runtime).isEmpty)
}

private final class ReplySequence: @unchecked Sendable {
    private let lock = NSLock()
    private var generations: [UInt64] = []

    func answer(_ request: LoadPatchRequest) -> LoadPatchResult {
        lock.withLock {
            generations.append(request.generation)
            if generations.count == 1 {
                return .rejected(reason: "not ready")
            }
            return .loaded(generation: request.generation, durationMs: 1,
                           registered: request.declarations.count, refreshed: nil)
        }
    }

    var seenGenerations: [UInt64] { lock.withLock { generations } }
}

@Test func aDeclinedAtomicLoadCommitsNoFileBaseline() async throws {
    let baselines = [
        #"struct A { func value() -> String { "old-a" } }"#,
        #"struct B { func value() -> String { "old-b" } }"#,
    ]
    let harness = try await atomicHarness(sources: baselines)
    defer { harness.stop() }
    try baselines[0].replacingOccurrences(of: "old-a", with: "new-a")
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    try baselines[1].replacingOccurrences(of: "old-b", with: "new-b")
        .write(to: harness.subjects[1], atomically: true, encoding: .utf8)

    let replies = ReplySequence()
    harness.runtime.responder = { envelope in
        guard envelope.type == "loadPatch",
              let request = try? envelope.decode(LoadPatchRequest.self) else { return nil }
        return ("loadResult", try! JSONEncoder().encode(replies.answer(request)))
    }

    guard case .rejected = await harness.coordinator.handle(changes: harness.subjects) else {
        Issue.record("the runtime refusal was not surfaced")
        return
    }
    guard case .applied(let generation, _, _, _, _, _, _, _) =
        await harness.coordinator.handle(changes: harness.subjects) else {
        Issue.record("the unchanged batch was not retried in full")
        return
    }
    #expect(generation == 1)
    #expect(replies.seenGenerations == [1, 1])
}

@Test func aCrossFileCarriedHelperSurvivesLaterGenerations() async throws {
    let baselines = [
        #"func subject() -> String { "old" }"#,
        #"func existing() -> String { "existing" }"#,
    ]
    let harness = try await atomicHarness(sources: baselines)
    defer { harness.stop() }
    try #"func subject() -> String { helper() }"#
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    try (baselines[1] + "\nfunc helper() -> String { \"new\" }\n")
        .write(to: harness.subjects[1], atomically: true, encoding: .utf8)

    guard case .applied(let first, _, let carried, _, _, _, _, _) =
        await harness.coordinator.handle(changes: harness.subjects) else {
        Issue.record("the cross-file helper did not land")
        return
    }
    #expect(first == 1)
    #expect(carried == ["helper()"])

    try #"func subject() -> String { helper() + "!" }"#
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .applied(let second, _, let carriedAgain, _, _, _, _, _) =
        await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the next generation lost the other file's helper")
        return
    }
    #expect(second == 2)
    #expect(carriedAgain == ["helper()"])

    let generated = try FileManager.default.contentsOfDirectory(
        at: harness.root.appendingPathComponent("patches"),
        includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent.hasPrefix("Patch_002_") && $0.pathExtension == "swift" }
    #expect(generated.count == 2)
    let sources = try generated.map { try String(contentsOf: $0, encoding: .utf8) }
    #expect(sources.contains { $0.contains("func helper() -> String") })
}

@Test func editingACrossFileCarriedHelperStartsANewGeneration() async throws {
    let baselines = [
        #"func subject() -> String { "old" }"#,
        #"func existing() -> String { "existing" }"#,
    ]
    let harness = try await atomicHarness(sources: baselines)
    defer { harness.stop() }
    try #"func subject() -> String { helper() }"#
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    try (baselines[1] + "\nfunc helper() -> String { \"first\" }\n")
        .write(to: harness.subjects[1], atomically: true, encoding: .utf8)
    guard case .applied(let first, _, _, _, _, _, _, _) =
        await harness.coordinator.handle(changes: harness.subjects) else {
        Issue.record("the initial cross-file patch did not load")
        return
    }
    #expect(first == 1)

    let revised = try String(contentsOf: harness.subjects[1], encoding: .utf8)
        .replacingOccurrences(of: "first", with: "second")
    try revised.write(to: harness.subjects[1], atomically: true, encoding: .utf8)
    guard case .applied(let second, let declarations, let carried, _, _, _, _, _) =
        await harness.coordinator.handle(change: harness.subjects[1]) else {
        Issue.record("editing only the carried helper was ignored")
        return
    }
    #expect(second == 2)
    #expect(declarations == ["subject()"])
    #expect(carried == ["helper()"])
    #expect(loadRequests(harness.runtime).map(\.generation) == [1, 2])
}

@Test func anEarlierCarryOnlySaveJoinsTheLaterCallingFile() async throws {
    let baselines = [
        #"func subject() -> String { "old" }"#,
        #"func existing() -> String { "existing" }"#,
    ]
    let harness = try await atomicHarness(sources: baselines)
    defer { harness.stop() }

    try (baselines[1] + "\nfunc helper() -> String { \"new\" }\n")
        .write(to: harness.subjects[1], atomically: true, encoding: .utf8)
    guard case .ignored = await harness.coordinator.handle(change: harness.subjects[1]) else {
        Issue.record("a carried-only save should wait for an observable caller")
        return
    }
    #expect(loadRequests(harness.runtime).isEmpty)

    try #"func subject() -> String { helper() }"#
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .applied(let generation, let declarations, let carried, _, _, _, _, _) =
        await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the pending helper did not join its caller")
        return
    }
    #expect(generation == 1)
    #expect(declarations == ["subject()"])
    #expect(carried == ["helper()"])
    #expect(loadRequests(harness.runtime).count == 1)
}

private final class DeliveryProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var deliveries = 0

    func mark() { lock.withLock { deliveries += 1 } }
    var count: Int { lock.withLock { deliveries } }
}

@Test(arguments: ["@inlinable", "@_alwaysEmitIntoClient"])
func aLocalPackageClientBodyEditIsRefusedBeforePatchBuild(attribute: String) async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("ember-client-body-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let sources = root.appendingPathComponent("Sources/FixtureDependency")
    try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
    try """
        // swift-tools-version: 6.0
        import PackageDescription
        let package = Package(name: "FixturePackage", targets: [.target(name: "FixtureDependency")])
        """.write(to: root.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
    let source = sources.appendingPathComponent("Dependency.swift")
    try "\(attribute) public func clientValue() -> Int { 1 }"
        .write(to: source, atomically: true, encoding: .utf8)

    let server = try IPCServer()
    defer { server.stop() }
    let patches = root.appendingPathComponent("patches")
    let context = BuildContext(
        moduleName: "App", swiftCompilerPath: "/usr/bin/true",
        swiftCompilerVersion: "test", targetTriple: "arm64-apple-macosx26.0",
        sdkPath: "/", sdkName: "macosx",
        appBinaryPath: root.appendingPathComponent("app").path,
        moduleSearchPaths: [root.path], extraCompilerFlags: [],
        sourceRoots: [sources.path], bundleIdentifier: "dev.swift-ember.client-body-test")
    let coordinator = PatchCoordinator(
        context: context, server: server, workDirectory: patches,
        deliver: { image in image }, inventory: ModuleInventory(keys: ["FixtureDependency": 1]))
    try await coordinator.primeBaselines(from: [sources])

    try "\(attribute) public func clientValue() -> Int { 2 }"
        .write(to: source, atomically: true, encoding: .utf8)
    guard case .rejected(let error) = await coordinator.handle(change: source) else {
        Issue.record("expected the local package body edit to require a rebuild")
        return
    }
    #expect(error.stage == .classify)
    #expect(error.recovery == .rebuild)
    let reason = attribute == "@inlinable"
        ? "@inlinable declarations are not made dynamic by -enable-implicit-dynamic"
        : "@_alwaysEmitIntoClient declarations are emitted into callers"
    #expect(error.description == """
        [CLASSIFY] Dependency.swift
        clientValue()[]: \(reason)

        Action: full rebuild required.
        """)
    #expect(!FileManager.default.fileExists(atPath: patches.appendingPathComponent("Patch_001.swift").path))
}

@Test func aCrossContextRefusalRefreshesEachPendingTransaction() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("ember-atomic-pending-contexts-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try """
        // swift-tools-version: 6.0
        import PackageDescription
        let package = Package(name: "Fixture", targets: [.target(name: "FeatureA"), .target(name: "FeatureB")])
        """.write(to: root.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)

    var sourcesByModule: [[URL]] = []
    for module in ["FeatureA", "FeatureB"] {
        let directory = root.appendingPathComponent("Sources/\(module)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let sources = try ["first", "second", "third"].map { name in
            let url = directory.appendingPathComponent("\(name).swift")
            try "func \(name)() -> String { \"old-\(module)-\(name)\" }"
                .write(to: url, atomically: true, encoding: .utf8)
            return url
        }
        sourcesByModule.append(sources)
    }

    let server = try IPCServer()
    defer { server.stop() }
    let patches = root.appendingPathComponent("patches")
    let context = BuildContext(
        moduleName: "App", swiftCompilerPath: "/usr/bin/true",
        swiftCompilerVersion: "test", targetTriple: "arm64-apple-macosx26.0",
        sdkPath: "/", sdkName: "macosx",
        appBinaryPath: root.appendingPathComponent("app").path,
        moduleSearchPaths: [root.path], extraCompilerFlags: [],
        sourceRoots: sourcesByModule.map { $0[0].deletingLastPathComponent().path },
        bundleIdentifier: "dev.swift-ember.atomic-pending-context-tests")
    let coordinator = PatchCoordinator(
        context: context, server: server, workDirectory: patches,
        deliver: { image in image },
        inventory: ModuleInventory(keys: ["FeatureA": 3, "FeatureB": 3]))
    try await coordinator.primeBaselines(
        from: sourcesByModule.map { $0[0].deletingLastPathComponent() })

    // Create one failed two-file unit in each compiler context. With no
    // runtime connected, both reach LOAD and retain their deferred URLs.
    for sources in sourcesByModule {
        for source in sources.prefix(2) {
            let current = try String(contentsOf: source, encoding: .utf8)
                .replacingOccurrences(of: "old-", with: "pending-")
            try current.write(to: source, atomically: true, encoding: .utf8)
        }
        guard case .rejected(let error) = await coordinator.handle(
            changes: Array(sources.prefix(2))),
              error.stage == .load else {
            Issue.record("the module transaction did not become pending")
            return
        }
    }

    // One later poll updates a member of each unit. They compile independently
    // into one image, and both targets must observe the latest disk contents.
    for sources in sourcesByModule {
        let current = try String(contentsOf: sources[0], encoding: .utf8)
            .replacingOccurrences(of: "pending-", with: "latest-")
        try current.write(to: sources[0], atomically: true, encoding: .utf8)
    }
    let newFeatureASource = try String(contentsOf: sourcesByModule[0][2], encoding: .utf8)
        .replacingOccurrences(of: "old-", with: "latest-")
    try newFeatureASource.write(
        to: sourcesByModule[0][2], atomically: true, encoding: .utf8)
    guard case .rejected(let refusal) = await coordinator.handle(
        changes: [sourcesByModule[0][0], sourcesByModule[0][2], sourcesByModule[1][0]]) else {
        Issue.record("the cross-module retry unexpectedly loaded without a runtime")
        return
    }
    #expect(refusal.stage == .load)

    // A sibling event retries FeatureA. The generated unit must contain the
    // latest first-file body rather than the contents from its first failure.
    guard case .rejected = await coordinator.handle(change: sourcesByModule[0][1]) else {
        Issue.record("the refreshed transaction did not retry")
        return
    }
    let generated = try FileManager.default.contentsOfDirectory(
        at: patches, includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent.hasPrefix("Patch_001") && $0.pathExtension == "swift" }
    let generatedSources = try generated.map { try String(contentsOf: $0, encoding: .utf8) }
    #expect(generatedSources.contains { $0.contains("latest-FeatureA-first") })
    #expect(!generatedSources.contains { $0.contains("pending-FeatureA-first") })
    #expect(generatedSources.contains { $0.contains("latest-FeatureA-third") })
}

@Test func aNewContextDoesNotDiscardThePendingContextItArrivesWith() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("ember-atomic-new-context-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try """
        // swift-tools-version: 6.0
        import PackageDescription
        let package = Package(name: "Fixture", targets: [.target(name: "FeatureA"), .target(name: "FeatureB")])
        """.write(to: root.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)

    let featureA = root.appendingPathComponent("Sources/FeatureA", isDirectory: true)
    let featureB = root.appendingPathComponent("Sources/FeatureB", isDirectory: true)
    try FileManager.default.createDirectory(
        at: featureA, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(
        at: featureB, withIntermediateDirectories: true)
    let first = featureA.appendingPathComponent("First.swift")
    let second = featureA.appendingPathComponent("Second.swift")
    let other = featureB.appendingPathComponent("Other.swift")
    try #"func first() -> String { "old-a-first" }"#
        .write(to: first, atomically: true, encoding: .utf8)
    try #"func second() -> String { "old-a-second" }"#
        .write(to: second, atomically: true, encoding: .utf8)
    try #"func other() -> String { "old-b-other" }"#
        .write(to: other, atomically: true, encoding: .utf8)

    let server = try IPCServer()
    defer { server.stop() }
    let patches = root.appendingPathComponent("patches")
    let context = BuildContext(
        moduleName: "App", swiftCompilerPath: "/usr/bin/true",
        swiftCompilerVersion: "test", targetTriple: "arm64-apple-macosx26.0",
        sdkPath: "/", sdkName: "macosx",
        appBinaryPath: root.appendingPathComponent("app").path,
        moduleSearchPaths: [root.path], extraCompilerFlags: [],
        sourceRoots: [featureA.path, featureB.path],
        bundleIdentifier: "dev.swift-ember.atomic-new-context-tests")
    let coordinator = PatchCoordinator(
        context: context, server: server, workDirectory: patches,
        deliver: { image in image },
        inventory: ModuleInventory(keys: ["FeatureA": 2, "FeatureB": 1]))
    try await coordinator.primeBaselines(from: [featureA, featureB])

    try #"func first() -> String { "pending-a-first" }"#
        .write(to: first, atomically: true, encoding: .utf8)
    try #"func second() -> String { "pending-a-second" }"#
        .write(to: second, atomically: true, encoding: .utf8)
    guard case .rejected(let pendingError) = await coordinator.handle(
        changes: [first, second]), pendingError.stage == .load else {
        Issue.record("the FeatureA transaction did not become pending")
        return
    }

    // This poll touches FeatureA's retained unit and introduces its first
    // FeatureB edit. A failed load of the combined image must not consume
    // either module's latest snapshot or FeatureA's unsaved sibling.
    try #"func first() -> String { "latest-a-first" }"#
        .write(to: first, atomically: true, encoding: .utf8)
    try #"func other() -> String { "latest-b-other" }"#
        .write(to: other, atomically: true, encoding: .utf8)
    guard case .rejected(let refusal) = await coordinator.handle(changes: [first, other]) else {
        Issue.record("the mixed compiler contexts unexpectedly loaded without a runtime")
        return
    }
    #expect(refusal.stage == .load)

    guard case .rejected(let retryError) = await coordinator.handle(change: second),
          retryError.stage == .load else {
        Issue.record("the retained FeatureA transaction did not retry as one unit")
        return
    }
    let generated = [
        patches.appendingPathComponent("Patch_001_001.swift"),
        patches.appendingPathComponent("Patch_001_002.swift"),
    ]
    let generatedSources = try generated.map { try String(contentsOf: $0, encoding: .utf8) }
    #expect(generatedSources.contains { $0.contains("latest-a-first") })
    #expect(generatedSources.contains { $0.contains("pending-a-second") })
}

@Test func aCrossModuleBatchProducesOneImageBeforeAnyLoadIsAttempted() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("ember-atomic-modules-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try """
        // swift-tools-version: 6.0
        import PackageDescription
        let package = Package(name: "Fixture", targets: [.target(name: "FeatureA"), .target(name: "FeatureB")])
        """.write(to: root.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
    let sources = try ["FeatureA", "FeatureB"].map { module in
        let directory = root.appendingPathComponent("Sources/\(module)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("Subject.swift")
        try "func value() -> String { \"old-\(module)\" }"
            .write(to: url, atomically: true, encoding: .utf8)
        return url
    }
    let server = try IPCServer()
    defer { server.stop() }
    let context = BuildContext(
        moduleName: "App", swiftCompilerPath: "/usr/bin/true",
        swiftCompilerVersion: "test", targetTriple: "arm64-apple-macosx26.0",
        sdkPath: "/", sdkName: "macosx",
        appBinaryPath: root.appendingPathComponent("app").path,
        moduleSearchPaths: [root.path], extraCompilerFlags: [],
        sourceRoots: sources.map { $0.deletingLastPathComponent().path },
        bundleIdentifier: "dev.swift-ember.atomic-module-tests")
    let delivery = DeliveryProbe()
    let coordinator = PatchCoordinator(
        context: context, server: server,
        workDirectory: root.appendingPathComponent("patches"),
        deliver: { image in delivery.mark(); return image },
        inventory: ModuleInventory(keys: ["FeatureA": 1, "FeatureB": 1]))
    try await coordinator.primeBaselines(
        from: sources.map { $0.deletingLastPathComponent() })
    for source in sources {
        let current = try String(contentsOf: source, encoding: .utf8)
            .replacingOccurrences(of: "old-", with: "new-")
        try current.write(to: source, atomically: true, encoding: .utf8)
    }

    guard case .rejected(let error) = await coordinator.handle(changes: sources) else {
        Issue.record("the cross-module batch unexpectedly loaded without a runtime")
        return
    }
    #expect(error.stage == .load)
    #expect(delivery.count == 1)
    let generated = try FileManager.default.contentsOfDirectory(
        at: root.appendingPathComponent("patches"), includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent.hasPrefix("Patch_001") && $0.pathExtension == "swift" }
    #expect(generated.count == 2)
    let generatedSources = try generated.map { try String(contentsOf: $0, encoding: .utf8) }
    #expect(generatedSources.contains { $0.contains("@testable import FeatureA") })
    #expect(generatedSources.contains { $0.contains("@testable import FeatureB") })

    // Retry just A and fail again. A's report must keep B as a sibling
    // while the ordinary retry itself stays local to A.
    guard case .rejected(let retryError) = await coordinator.handle(change: sources[0]) else {
        Issue.record("the individual retry unexpectedly loaded without a runtime")
        return
    }
    #expect(retryError.stage == .load)
    #expect(delivery.count == 2)

    // Only the union of both reports can wake B on this revert. Without
    // it the coordinator returns the pending-save refusal before delivery.
    try "func value() -> String { \"old-FeatureA\" }"
        .write(to: sources[0], atomically: true, encoding: .utf8)
    guard case .rejected(let remaining) = await coordinator.handle(change: sources[0]) else {
        Issue.record("reverting FeatureA did not retry FeatureB")
        return
    }
    #expect(remaining.stage == .load)
    #expect(delivery.count == 3)
}

@Test func aLaterModuleCompileFailureDeliversNoPartialImage() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("ember-atomic-module-compile-failure-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try """
        // swift-tools-version: 6.0
        import PackageDescription
        let package = Package(name: "Fixture", targets: [.target(name: "FeatureA"), .target(name: "FeatureB")])
        """.write(to: root.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)

    let sources = try ["FeatureA", "FeatureB"].map { module in
        let directory = root.appendingPathComponent("Sources/\(module)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("Subject.swift")
        try "func value() -> String { \"old-\(module)\" }"
            .write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    let compiler = root.appendingPathComponent("compiler.sh")
    try """
        #!/bin/sh
        case "$*" in
          *Patch_001_002*) echo "intentional second-module failure" >&2; exit 1 ;;
          *) exit 0 ;;
        esac
        """.write(to: compiler, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o755], ofItemAtPath: compiler.path)
    try FileManager.default.createSymbolicLink(
        at: root.appendingPathComponent("swift"), withDestinationURL: URL(fileURLWithPath: "/usr/bin/swift"))

    let server = try IPCServer()
    defer { server.stop() }
    let context = BuildContext(
        moduleName: "App", swiftCompilerPath: compiler.path,
        swiftCompilerVersion: "test", targetTriple: "arm64-apple-macosx26.0",
        sdkPath: "/", sdkName: "macosx",
        appBinaryPath: root.appendingPathComponent("app").path,
        moduleSearchPaths: [root.path], extraCompilerFlags: [],
        sourceRoots: sources.map { $0.deletingLastPathComponent().path },
        bundleIdentifier: "dev.swift-ember.atomic-module-compile-failure-tests")
    let delivery = DeliveryProbe()
    let coordinator = PatchCoordinator(
        context: context, server: server,
        workDirectory: root.appendingPathComponent("patches"),
        deliver: { image in delivery.mark(); return image },
        inventory: ModuleInventory(keys: ["FeatureA": 1, "FeatureB": 1]))
    try await coordinator.primeBaselines(from: sources.map { $0.deletingLastPathComponent() })
    for source in sources {
        let current = try String(contentsOf: source, encoding: .utf8)
            .replacingOccurrences(of: "old-", with: "new-")
        try current.write(to: source, atomically: true, encoding: .utf8)
    }

    guard case .rejected(let error) = await coordinator.handle(changes: sources) else {
        Issue.record("the failed compiler batch was not rejected")
        return
    }
    #expect(error.stage == .compile)
    #expect(error.reason.contains("intentional second-module failure"))
    #expect(delivery.count == 0)
}

// MARK: - Reverting a reported failure

/// The reported failure's way out is often to put the file back the way the
/// app runs it. That save used to answer nothing, so `wait` sat out its whole
/// timeout after the developer had already done the right thing.
@Test func revertingAFailedEditAnswersUnchangedOnce() async throws {
    let baselines = [
        #"func subject() -> String { "old" }"#,
    ]
    let harness = try await atomicHarness(sources: baselines, deliveryFailures: .max)
    defer { harness.stop() }
    try #"func subject() -> String { "new" }"#
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .rejected(let failure) =
        await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the injected transfer failure did not reject the save")
        return
    }
    #expect(failure.stage == .transfer)

    try baselines[0].write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .unchanged(let urls) =
        await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the revert of a failed edit did not answer unchanged")
        return
    }
    #expect(urls == [harness.subjects[0]])

    // Once. An unchanged save after that is the silence it always was.
    guard case .ignored =
        await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("unchanged was answered a second time")
        return
    }
}

/// A refusal answers the same way: putting the refused file back leaves the
/// app already running the sources, which is a result for `wait`.
@Test func revertingARefusedEditAnswersUnchanged() async throws {
    let baselines = [
        #"struct Unsafe { func value() -> Int { 1 } }"#,
    ]
    let harness = try await atomicHarness(sources: baselines, deliveryFailures: .max)
    defer { harness.stop() }
    try #"struct Unsafe { var stored = 1; func value() -> Int { 2 } }"#
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .rejected(let refusal) =
        await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the unsafe edit was not refused")
        return
    }
    #expect(refusal.recovery == .rebuild)

    try baselines[0].write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .unchanged(let urls) =
        await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the revert of a refused edit did not answer unchanged")
        return
    }
    #expect(urls == [harness.subjects[0]])
}

/// A module that exports no replacement keys refuses the save. That refusal
/// is reported for the file, so putting it back answers `unchanged` -- it
/// used to be the one rejection that was never recorded.
@Test func revertingAnEditInAnUninstrumentedModuleAnswersUnchanged() async throws {
    let baselines = [
        #"func subject() -> String { "old" }"#,
    ]
    let harness = try await atomicHarness(sources: baselines, deliveryFailures: .max, patchable: false)
    defer { harness.stop() }
    try #"func subject() -> String { "new" }"#
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .rejected(let refusal) =
        await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the uninstrumented module was not refused")
        return
    }
    #expect(refusal.reason.contains("exports no dynamic replacement keys"))

    try baselines[0].write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .unchanged(let urls) =
        await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the revert of the uninstrumented-module refusal did not answer unchanged")
        return
    }
    #expect(urls == [harness.subjects[0]])
}

/// A module whose compiler settings cannot be read refuses the save the
/// same way, and its revert answers `unchanged` too.
@Test func revertingAnEditWithUnreadableCompilerSettingsAnswersUnchanged() async throws {
    let baselines = [
        #"func subject() -> String { "old" }"#,
    ]
    let harness = try await atomicHarness(sources: baselines, deliveryFailures: .max, module: "Other")
    defer { harness.stop() }
    try #"func subject() -> String { "new" }"#
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .rejected(let refusal) =
        await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the unreadable settings were not refused")
        return
    }
    #expect(refusal.reason.contains("compiler settings are unavailable"))

    try baselines[0].write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .unchanged(let urls) =
        await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the revert of the unreadable-settings refusal did not answer unchanged")
        return
    }
    #expect(urls == [harness.subjects[0]])
}

/// A file that was never reported stays silent: no-change saves of it are the
/// non-events they always were.
@Test func anUnchangedSaveOfAnUnreportedFileStaysSilent() async throws {
    let baselines = [
        #"func subject() -> String { "old" }"#,
    ]
    let harness = try await atomicHarness(sources: baselines, deliveryFailures: .max)
    defer { harness.stop() }
    guard case .ignored =
        await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("an unreported no-change save answered")
        return
    }
}

/// An addition with no caller stays pending, and so does its revert: the app
/// never ran the addition, but nothing was ever reported for the file, and
/// `unchanged` exists to close reported failures, not to narrate saves.
@Test func anUnusedAdditionAndItsRevertStayPendingAndSilent() async throws {
    let baselines = [
        #"func subject() -> String { "old" }"#,
    ]
    let harness = try await atomicHarness(sources: baselines, deliveryFailures: .max)
    defer { harness.stop() }
    try (baselines[0] + "\nfunc helper() -> String { \"unused\" }\n")
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .ignored =
        await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the addition-only save did not stay pending")
        return
    }

    try baselines[0].write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .ignored =
        await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the revert of an unreported addition answered unchanged")
        return
    }
}

/// Reverting only part of a failed batch is not a result: the app does not
/// represent the sources until the last failed file is back too, and saying
/// `unchanged` early would end `wait` ahead of the real outcome.
@Test func revertingOnlyPartOfAFailedBatchStaysPendingUntilTheLastFile() async throws {
    let baselines = [
        #"func subject() -> String { "old" }"#,
        #"func existing() -> String { "existing" }"#,
    ]
    let harness = try await atomicHarness(sources: baselines, deliveryFailures: .max)
    defer { harness.stop() }
    try #"func subject() -> String { "new" }"#
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    try (baselines[1] + "\nfunc helper() -> String { \"new\" }\n")
        .write(to: harness.subjects[1], atomically: true, encoding: .utf8)
    guard case .rejected = await harness.coordinator.handle(changes: harness.subjects) else {
        Issue.record("the injected failure did not reject the batch")
        return
    }

    try baselines[0].write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .ignored = await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the partial revert answered unchanged")
        return
    }

    // The last file's revert is the save that completes the return, and it
    // is the one that says so.
    try baselines[1].write(to: harness.subjects[1], atomically: true, encoding: .utf8)
    guard case .unchanged(let urls) =
        await harness.coordinator.handle(change: harness.subjects[1]) else {
        Issue.record("the completing revert did not answer unchanged")
        return
    }
    #expect(urls == [harness.subjects[1]])
}

/// The whole chain against a live session: the failed save, the `unchanged`
/// revert, and then a real edit of the same file reloading normally.
@Test func anEditAfterUnchangedReloadsThroughTheLiveSession() async throws {
    let baselines = [
        #"func subject() -> String { "old" }"#,
    ]
    let harness = try await atomicHarness(sources: baselines, deliveryFailures: 1)
    defer { harness.stop() }
    try #"func subject() -> String { "new" }"#
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .rejected = await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the injected transfer failure did not reject the save")
        return
    }

    try baselines[0].write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .unchanged = await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the revert of a failed edit did not answer unchanged")
        return
    }

    try #"func subject() -> String { "fixed" }"#
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .applied(_, let declarations, _, _, _, _, _, _) =
        await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the edit after unchanged did not reload")
        return
    }
    #expect(declarations == ["subject()"])
}

@Test func aRevertRepeatsSessionUncertainUntilRelaunch() async throws {
    let baselines = [
        #"func subject() -> String { "old" }"#,
    ]
    let harness = try await atomicHarness(sources: baselines)
    defer { harness.stop() }
    let replies = PoisonThenLoadSequence()
    harness.runtime.responder = { envelope in
        guard envelope.type == "loadPatch",
              let request = try? envelope.decode(LoadPatchRequest.self) else { return nil }
        return ("loadResult", try! JSONEncoder().encode(replies.answer(request)))
    }
    try #"func subject() -> String { "new" }"#
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .rejected = await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the poisoned load was not reported")
        return
    }

    try baselines[0].write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .sessionUncertain = await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the revert did not repeat session_uncertain")
        return
    }
    let replacement = try await harness.relaunch()
    defer { replacement.disconnect() }
    guard case .unchanged = await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the report was lost before recovery")
        return
    }
    try #"func subject() -> String { "fixed" }"#
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .applied = await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the fresh process could not reload")
        return
    }
}

private extension AtomicHarness {
    func relaunch() async throws -> FakeRuntime {
        let replacement = FakeRuntime(port: server.port)
        #expect(await replacement.connect())
        let hello = try #require(server.currentSession?.hello)
        replacement.responder = runtime.responder
        try replacement.send(type: "hello", payload: Hello(
            token: server.token, buildIdentity: hello.buildIdentity, moduleName: "Fixture",
            processId: 2, loadedGenerations: [], buildMatchesProcess: true))
        try await eventually { server.currentSession?.hello.processId == 2 }
        return replacement
    }
}

@Test func aRelaunchNoticedDuringTheSaveKeepsTheReportedRevert() async throws {
    let original = "func subject() -> Int { 0 }"
    let harness = try await atomicHarness(sources: [original])
    defer { harness.stop() }
    let file = harness.subjects[0]
    try "func subject() -> Int { 1 }".write(to: file, atomically: true, encoding: .utf8)
    guard case .applied = await harness.coordinator.handle(change: file) else {
        Issue.record("initial patch failed")
        return
    }
    try "struct Replacement {}".write(to: file, atomically: true, encoding: .utf8)
    guard case .rejected = await harness.coordinator.handle(change: file) else {
        Issue.record("missing refusal")
        return
    }
    try original.write(to: file, atomically: true, encoding: .utf8)
    let replacement = try await harness.relaunch()
    defer { replacement.disconnect() }
    guard case .unchanged(let files) = await harness.coordinator.handle(change: file) else {
        Issue.record("the new process runs the build, but the save lost its answer")
        return
    }
    #expect(files == [file])
}

@Test func aDisconnectedRevertReportsLoadFailure() async throws {
    let original = "func subject() -> Int { 0 }"
    let harness = try await atomicHarness(sources: [original])
    defer { harness.stop() }
    let file = harness.subjects[0]
    try "func subject() -> Int { 1 }".write(to: file, atomically: true, encoding: .utf8)
    guard case .applied = await harness.coordinator.handle(change: file) else {
        Issue.record("initial patch failed")
        return
    }
    harness.runtime.disconnect()
    try await eventually { harness.server.currentSession == nil }
    try "func subject() -> Int { 2 }".write(to: file, atomically: true, encoding: .utf8)
    guard case .rejected = await harness.coordinator.handle(change: file) else {
        Issue.record("missing load failure")
        return
    }
    try "func subject() -> Int { 1 }".write(to: file, atomically: true, encoding: .utf8)
    guard case .rejected(let error) = await harness.coordinator.handle(change: file) else {
        Issue.record("the disconnected revert did not fail")
        return
    }
    #expect(error.stage == .load)
    #expect(error.reason.contains("no app is connected"))
}

/// After a relaunch the changed sources are owed to the fresh process again.
/// Taking one of them back while another is still owed is not a result: the
/// relaunched app does not represent the sources yet.
@Test func aRevertWhileARelaunchStillHasChangesToReapplyStaysSilent() async throws {
    let baselines = [
        #"func subject() -> String { "old" }"#,
        #"func existing() -> String { "existing" }"#,
    ]
    let harness = try await atomicHarness(sources: baselines)
    defer { harness.stop() }
    try #"func subject() -> String { "new" }"#
        .write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    try (baselines[1] + "\nfunc helper() -> String { \"new\" }\n")
        .write(to: harness.subjects[1], atomically: true, encoding: .utf8)
    guard case .applied = await harness.coordinator.handle(changes: harness.subjects) else {
        Issue.record("the batch did not reload")
        return
    }

    try "struct Replacement {}".write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .rejected = await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("missing refusal before relaunch")
        return
    }
    let replacement = try await harness.relaunch()
    defer { replacement.disconnect() }
    try baselines[0].write(to: harness.subjects[0], atomically: true, encoding: .utf8)
    guard case .ignored = await harness.coordinator.handle(change: harness.subjects[0]) else {
        Issue.record("the revert answered unchanged while a change was still owed to the relaunched app")
        return
    }
    try baselines[1].write(to: harness.subjects[1], atomically: true, encoding: .utf8)
    guard case .ignored = await harness.coordinator.handle(change: harness.subjects[1]) else {
        Issue.record("relaunch alone should not report a failure for the helper")
        return
    }
}

private func twoModuleHarness(deliveryFailures: Int = 0) async throws -> AtomicHarness {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("ember-atomic-reloaded-silent-\(UUID().uuidString)")
    let featureA = root.appendingPathComponent("FeatureA", isDirectory: true)
    let featureB = root.appendingPathComponent("FeatureB", isDirectory: true)
    try FileManager.default.createDirectory(at: featureA, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: featureB, withIntermediateDirectories: true)
    let subject = featureA.appendingPathComponent("Subject.swift")
    let existing = featureB.appendingPathComponent("Existing.swift")
    let existingBaseline = #"func existing() -> String { "existing" }"#
    try #"func subject() -> String { "old" }"#
        .write(to: subject, atomically: true, encoding: .utf8)
    try existingBaseline.write(to: existing, atomically: true, encoding: .utf8)
    let image = root.appendingPathComponent("Patch.dylib")
    try Data().write(to: image)

    let server = try IPCServer()
    let port = try await server.start()
    // The two modules arrive the way a foreign module does in a hand-written
    // context: a `sourceModules` override for membership, and the Xcode
    // target's flags for the patch compile.
    let context = BuildContext(
        moduleName: "App", swiftCompilerPath: "/usr/bin/true",
        swiftCompilerVersion: "test", targetTriple: "arm64-apple-macosx26.0",
        sdkPath: "/", sdkName: "macosx",
        appBinaryPath: root.appendingPathComponent("app").path,
        moduleSearchPaths: [root.path], extraCompilerFlags: [],
        sourceRoots: [featureA.path, featureB.path],
        bundleIdentifier: "dev.swift-ember.reloaded-silent-tests",
        sourceModules: [featureA.path: "FeatureA", featureB.path: "FeatureB"],
        xcodeSourceTargets: [
            .init(directory: featureA.path, module: "FeatureA", compilerFlags: []),
            .init(directory: featureB.path, module: "FeatureB", compilerFlags: []),
        ])
    let deliveries = DeliverySequence(image: image, failures: deliveryFailures)
    let coordinator = PatchCoordinator(
        context: context, server: server,
        workDirectory: root.appendingPathComponent("patches"),
        deliver: { _ in try deliveries.deliver() },
        inventory: ModuleInventory(keys: ["FeatureA": 1, "FeatureB": 1]))
    try await coordinator.primeBaselines(from: [featureA, featureB])

    let runtime = FakeRuntime(port: port)
    #expect(await runtime.connect(), "the fake runtime never connected")
    try runtime.send(type: "hello", payload: Hello(
        token: server.token, buildIdentity: context.identity,
        moduleName: "App", processId: 1,
        loadedGenerations: [], buildMatchesProcess: true))
    try await eventually { server.currentSession != nil }
    runtime.responder = { envelope in
        guard envelope.type == "loadPatch",
              let request = try? envelope.decode(LoadPatchRequest.self) else { return nil }
        let result = LoadPatchResult.loaded(
            generation: request.generation, durationMs: 1,
            registered: request.declarations.count, refreshed: nil)
        return ("loadResult", try! JSONEncoder().encode(result))
    }

    return AtomicHarness(coordinator: coordinator, runtime: runtime, server: server,
                         root: root, subjects: [subject, existing])
}

@Test func aFailedSingleModuleRetryKeepsTheOtherModuleInTheReport() async throws {
    let harness = try await twoModuleHarness(deliveryFailures: 2)
    defer { harness.stop() }
    let first = harness.subjects[0]
    let second = harness.subjects[1]
    let original = try String(contentsOf: first, encoding: .utf8)
    try #"func subject() -> String { "edited" }"#
        .write(to: first, atomically: true, encoding: .utf8)
    try #"func existing() -> String { "still pending" }"#
        .write(to: second, atomically: true, encoding: .utf8)

    for poll in [[first, second], [first]] {
        guard case .rejected(let error) = await harness.coordinator.handle(changes: poll),
              error.stage == .transfer else {
            Issue.record("expected the image for \(poll) to fail during transfer")
            return
        }
    }

    try original.write(to: first, atomically: true, encoding: .utf8)
    guard case .applied(_, let declarations, _, _, _, _, _, _) =
        await harness.coordinator.handle(change: first) else {
        Issue.record("the second failure erased the other module from the original report")
        return
    }
    #expect(declarations == ["existing()"])
}

/// A save that reloads records nothing against its files: the recording is
/// for reports that did not reach the process. The poll spans two modules
/// here -- the second module's addition has no caller, so only the first
/// module's edit is in the image and the addition stays pending -- and after
/// the reload, taking the addition back out must stay silent rather than
/// answer `unchanged` for a file whose saves were never reported.
@Test func aReloadedSaveRecordsNothingAgainstItsFiles() async throws {
    let harness = try await twoModuleHarness()
    defer { harness.stop() }
    let coordinator = harness.coordinator
    let subject = harness.subjects[0]
    let existing = harness.subjects[1]
    let existingBaseline = try String(contentsOf: existing, encoding: .utf8)
    try #"func subject() -> String { "new" }"#
        .write(to: subject, atomically: true, encoding: .utf8)
    try (existingBaseline + "\nfunc helper() -> String { \"new\" }\n")
        .write(to: existing, atomically: true, encoding: .utf8)
    guard case .applied = await coordinator.handle(changes: [subject, existing]) else {
        Issue.record("the cross-module batch did not reload")
        return
    }

    try existingBaseline.write(to: existing, atomically: true, encoding: .utf8)
    guard case .ignored = await coordinator.handle(change: existing) else {
        Issue.record("the revert of an unreported addition answered unchanged")
        return
    }

    // Fail each module separately. One revert must not load the other
    // module or claim the entire source tree is now current.
    let second = #"func existing() -> String { "updated" }"#
    try "struct Replacement {}".write(to: subject, atomically: true, encoding: .utf8)
    try "struct OtherReplacement {}".write(to: existing, atomically: true, encoding: .utf8)
    for file in [subject, existing] {
        guard case .rejected = await coordinator.handle(change: file) else {
            Issue.record("the independent refusal was lost")
            return
        }
    }
    try #"func subject() -> String { "new" }"#
        .write(to: subject, atomically: true, encoding: .utf8)
    guard case .rejected(let pending) = await coordinator.handle(change: subject) else {
        Issue.record("an unrelated failure is still pending")
        return
    }
    #expect(pending.reason.contains("Existing.swift"))
    try existingBaseline.write(to: existing, atomically: true, encoding: .utf8)
    guard case .unchanged = await coordinator.handle(change: existing) else {
        Issue.record("the independent reports were not cleared")
        return
    }

    // A new failure involving both modules must retry the remaining edit
    // when the other one is taken back, even without another event for it.
    try second.write(to: existing, atomically: true, encoding: .utf8)
    try "struct Replacement {}".write(to: subject, atomically: true, encoding: .utf8)
    guard case .rejected = await coordinator.handle(changes: [subject, existing]) else {
        Issue.record("the unsafe cross-module batch was not refused")
        return
    }
    try #"func subject() -> String { "new" }"#
        .write(to: subject, atomically: true, encoding: .utf8)
    guard case .applied(_, let declarations, _, _, _, _, _, _) =
        await coordinator.handle(change: subject) else {
        Issue.record("the remaining module did not reload")
        return
    }
    #expect(declarations == ["existing()"])
}

private let subjectBaseline = #"func subject() -> String { "old" }"#
private let siblingBaseline = #"func sibling() -> String { "old" }"#
private let helperBaseline = #"func helper() -> String { "old" }"#

private func unresolvedHarness(
    added: Bool, transferFailures: Int = 0, siblingInSameTarget: Bool = false
) async throws -> AtomicHarness {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("ember-unresolved-\(UUID().uuidString)")
    let featureA = root.appendingPathComponent("FeatureA", isDirectory: true)
    let featureB = root.appendingPathComponent("FeatureB", isDirectory: true)
    let other = root.appendingPathComponent("Other", isDirectory: true)
    try FileManager.default.createDirectory(at: featureA, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: featureB, withIntermediateDirectories: true)
    let sibling = (siblingInSameTarget ? featureA : featureB).appendingPathComponent("Sibling.swift")
    try siblingBaseline.write(to: sibling, atomically: true, encoding: .utf8)
    let subject = featureA.appendingPathComponent("Subject.swift")
    try subjectBaseline.write(to: subject, atomically: true, encoding: .utf8)
    let server = try IPCServer()
    let port = try await server.start()
    let context = BuildContext(
        moduleName: "App", swiftCompilerPath: "/usr/bin/true",
        swiftCompilerVersion: "test", targetTriple: "arm64-apple-macosx26.0",
        sdkPath: "/", sdkName: "macosx",
        appBinaryPath: root.appendingPathComponent("app").path,
        moduleSearchPaths: [root.path], extraCompilerFlags: [],
        sourceRoots: [featureA.path, featureB.path, other.path],
        bundleIdentifier: "dev.swift-ember.unresolved-tests",
        sourceModules: [featureA.path: "FeatureA", featureB.path: "FeatureB"],
        xcodeSourceTargets: [
            .init(directory: featureA.path, module: "FeatureA", compilerFlags: []),
            .init(directory: featureB.path, module: "FeatureB", compilerFlags: []),
        ])
    let image = root.appendingPathComponent("Patch.dylib")
    try Data().write(to: image)
    let deliveries = DeliverySequence(image: image, failures: transferFailures)
    let coordinator = PatchCoordinator(
        context: context, server: server,
        workDirectory: root.appendingPathComponent("patches"),
        deliver: { _ in try deliveries.deliver() },
        inventory: ModuleInventory(keys: ["FeatureA": 1, "FeatureB": 1]))
    let newFile = other.appendingPathComponent("Helper.swift")
    if !added {
        try helperBaseline.write(to: newFile, atomically: true, encoding: .utf8)
    }
    try await coordinator.primeBaselines(from: [featureA, featureB, other])
    let runtime = FakeRuntime(port: port)
    #expect(await runtime.connect())
    try runtime.send(type: "hello", payload: Hello(
        token: server.token, buildIdentity: context.identity, moduleName: "App",
        processId: 1, loadedGenerations: [], buildMatchesProcess: true))
    try await eventually { server.currentSession != nil }
    runtime.responder = { envelope in
        guard envelope.type == "loadPatch",
              let request = try? envelope.decode(LoadPatchRequest.self) else { return nil }
        let result = LoadPatchResult.loaded(
            generation: request.generation, durationMs: 1,
            registered: request.declarations.count, refreshed: nil)
        return ("loadResult", try! JSONEncoder().encode(result))
    }
    try #"func helper() -> String { "new" }"#.write(to: newFile, atomically: true, encoding: .utf8)

    return AtomicHarness(coordinator: coordinator, runtime: runtime, server: server,
                         root: root, subjects: [subject, sibling, newFile])
}

private extension AtomicHarness {
    func expectMembershipRefusal(_ changes: [URL], helper: URL, added: Set<URL> = [],
                                 recovery: EmberError.Recovery) async {
        guard case .rejected(let error) = await coordinator.handle(changes: changes, added: added) else {
            Issue.record("missing source module refusal for \(changes)")
            return
        }
        #expect(error.stage == .classify)
        #expect(error.recovery == recovery)
        #expect(error.reason.contains(helper.lastPathComponent))
    }

    func expectReload(_ file: URL, function: String, version: Int) async throws {
        try "func \(function)() -> String { \"edit-\(version)\" }"
            .write(to: file, atomically: true, encoding: .utf8)
        let outcome = await coordinator.handle(change: file)
        guard case .applied(_, let declarations, _, _, _, _, _, _) = outcome else {
            Issue.record("edit \(version) to \(file.lastPathComponent) did not reload: \(outcome)")
            return
        }
        #expect(declarations == ["\(function)()"])
    }
}

@Test(arguments: [true, false], [true, false])
func aRevertOnlyRetriesUnresolvedSourcesFromItsOwnSave(added: Bool, sameSave: Bool) async throws {
    let harness = try await unresolvedHarness(added: added, transferFailures: sameSave ? 0 : 1)
    defer { harness.stop() }
    let subject = harness.subjects[0]
    let sibling = harness.subjects[1]
    let helper = harness.subjects[2]
    let additions: Set<URL> = added ? [helper] : []
    let recovery: EmberError.Recovery = added ? .rebuild : .configure
    if !sameSave {
        await harness.expectMembershipRefusal([helper], helper: helper, added: additions, recovery: recovery)
    }
    try #"func subject() -> String { helper() }"#.write(to: subject, atomically: true, encoding: .utf8)
    if sameSave {
        await harness.expectMembershipRefusal([subject, helper], helper: helper, added: additions, recovery: recovery)
    } else {
        guard case .rejected(let failure) = await harness.coordinator.handle(change: subject),
              failure.stage == .transfer else {
            Issue.record("expected the injected transfer failure")
            return
        }
    }

    try subjectBaseline.write(to: subject, atomically: true, encoding: .utf8)
    if sameSave {
        await harness.expectMembershipRefusal([subject], helper: helper, recovery: recovery)
        try await harness.expectReload(subject, function: "subject", version: 1)
        try helperBaseline.write(to: helper, atomically: true, encoding: .utf8)
        await harness.expectMembershipRefusal([helper], helper: helper, recovery: recovery)
        try await harness.expectReload(subject, function: "subject", version: 2)
        try await harness.expectReload(sibling, function: "sibling", version: 1)
        return
    }

    // Only a rejection with rebuild recovery can start an automatic build.
    let outcome = await harness.coordinator.handle(change: subject)
    if case .unchanged(let files) = outcome {
        #expect(files == [subject])
    } else {
        Issue.record("expected unchanged, got \(outcome)")
    }
    try await harness.expectReload(subject, function: "subject", version: 1)
    try await harness.expectReload(subject, function: "subject", version: 2)
    await harness.expectMembershipRefusal([helper], helper: helper, recovery: recovery)
    try await harness.expectReload(subject, function: "subject", version: 3)
}

@Test(arguments: [true, false], [true, false])
func bothRevertOrdersReportTheUnresolvedSiblingAndReleaseBothTargets(
    added: Bool, firstModuleFirst: Bool
) async throws {
    let harness = try await unresolvedHarness(added: added)
    defer { harness.stop() }
    let files = Array(harness.subjects.prefix(2))
    let helper = harness.subjects[2]
    let recovery: EmberError.Recovery = added ? .rebuild : .configure
    for (file, name) in zip(files, ["subject", "sibling"]) {
        try "func \(name)() -> String { helper() }".write(to: file, atomically: true, encoding: .utf8)
    }
    await harness.expectMembershipRefusal(files + [helper], helper: helper,
                                          added: added ? [helper] : [], recovery: recovery)
    for index in firstModuleFirst ? [0, 1] : [1, 0] {
        let baseline = index == 0 ? subjectBaseline : siblingBaseline
        try baseline.write(to: files[index], atomically: true, encoding: .utf8)
        await harness.expectMembershipRefusal([files[index]], helper: helper, recovery: recovery)
    }
    try await harness.expectReload(files[0], function: "subject", version: 1)
    try await harness.expectReload(files[1], function: "sibling", version: 1)
}

@Test func aLinkedUnresolvedSourceDoesNotKeepTheRevertedTargetBlocked() async throws {
    let harness = try await unresolvedHarness(added: true)
    defer { harness.stop() }
    let subject = harness.subjects[0]
    let helper = harness.subjects[2]
    let link = helper.deletingLastPathComponent().appendingPathComponent("Link.swift")
    try "func link() -> Int { 1 }".write(to: link, atomically: true, encoding: .utf8)
    try #"func subject() -> String { "one" }"#.write(to: subject, atomically: true, encoding: .utf8)
    await harness.expectMembershipRefusal([subject, link], helper: link, added: [link], recovery: .rebuild)
    await harness.expectMembershipRefusal([helper, link], helper: helper, added: [helper], recovery: .rebuild)
    try FileManager.default.removeItem(at: link)
    await harness.coordinator.discardRemovedSourceWithoutBaseline(link)
    try subjectBaseline.write(to: subject, atomically: true, encoding: .utf8)
    await harness.expectMembershipRefusal([subject], helper: helper, recovery: .rebuild)
    try await harness.expectReload(subject, function: "subject", version: 1)
}

@Test(arguments: [true, false])
func aPendingEditStillWaitsForItsBlocker(afterSiblingRevert: Bool) async throws {
    let harness = try await unresolvedHarness(added: false, siblingInSameTarget: true)
    defer { harness.stop() }
    let subject = harness.subjects[0]
    let sibling = harness.subjects[1]
    let helper = harness.subjects[2]
    try #"func subject() -> String { helper() }"#.write(to: subject, atomically: true, encoding: .utf8)
    if afterSiblingRevert {
        try #"func sibling() -> String { helper() }"#.write(to: sibling, atomically: true, encoding: .utf8)
        await harness.expectMembershipRefusal([subject, sibling, helper], helper: helper, recovery: .configure)
        try siblingBaseline.write(to: sibling, atomically: true, encoding: .utf8)
        await harness.expectMembershipRefusal([sibling], helper: helper, recovery: .configure)
    } else {
        await harness.expectMembershipRefusal([subject, helper], helper: helper, recovery: .configure)
    }
    try #"func subject() -> String { "different" }"#.write(to: subject, atomically: true, encoding: .utf8)
    guard case .rejected(let error) = await harness.coordinator.handle(change: subject) else {
        Issue.record("a second edit bypassed the unresolved sibling")
        return
    }
    #expect(error.recovery == .editAndRetry)
    #expect(error.reason.contains("Helper.swift"))
    try subjectBaseline.write(to: subject, atomically: true, encoding: .utf8)
    await harness.expectMembershipRefusal([subject], helper: helper, recovery: .configure)
    try await harness.expectReload(subject, function: "subject", version: 1)
}

@Test func aManualBuildInvalidatesAnUnverifiedRevert() async throws {
    let baseline = "func subject() -> Int { 0 }"
    let harness = try await atomicHarness(sources: [baseline])
    defer { harness.stop() }
    let file = harness.subjects[0]
    try "struct Replacement {}".write(to: file, atomically: true, encoding: .utf8)
    guard case .rejected = await harness.coordinator.handle(change: file) else {
        Issue.record("the unsafe change was not refused")
        return
    }
    let binary = harness.root.appendingPathComponent("app")
    try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: binary.path)
    #expect(!BuildUUID(binary: binary.path).current().isEmpty)
    try baseline.write(to: file, atomically: true, encoding: .utf8)
    guard case .rejected(let failure) = await harness.coordinator.handle(change: file) else {
        Issue.record("the watcher trusted a stale source baseline")
        return
    }
    #expect(failure.stage == .watch)
    #expect(failure.recovery == .rebuild)
}
