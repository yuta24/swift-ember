import Foundation
import Testing
import EmberCore
@testable import EmberDaemon

/// DESIGN.md section 17: a load or registration failure may leave the process
/// in a state nobody can describe, and the session should say so rather than
/// carry on patching it.
///
/// What these pin is *which* failures mean that. A classifier refusal and a
/// runtime that declines both end in a refusal, and neither touched the running
/// process. Only a load that may have half-happened poisons the session.
///
/// The first version of this file reached TRANSFER and stopped, so two of its
/// tests passed while asserting nothing. Delivery is stubbed here so the load
/// path is actually reached.

private struct Harness {
    let coordinator: PatchCoordinator
    let runtime: FakeRuntime
    let subject: URL
    let root: URL
    let server: IPCServer
    let identity: String

    var coordinatorServerHasSession: Bool { server.currentSession != nil }
}

/// A coordinator wired to a connected fake runtime, with compilation and
/// delivery stubbed so that what the runtime answers is what decides the
/// outcome.
private func harness(answering answer: @escaping @Sendable () -> LoadPatchResult,
                     processId: Int32 = 1,
                     source: String = #"struct S { func f() -> String { "old" } }"#,
                     sourceLocation: SourceLocation = #_sourceLocation) async throws -> Harness {
    let root = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("ember-uncertain-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    let subject = root.appendingPathComponent("S.swift")
    try source.write(to: subject, atomically: true, encoding: .utf8)

    let image = root.appendingPathComponent("Patch.dylib")
    try Data().write(to: image)

    let server = try IPCServer()
    let port = try await server.start()

    let context = BuildContext(
        moduleName: "Fixture", swiftCompilerPath: "/usr/bin/true",
        swiftCompilerVersion: "test", targetTriple: "arm64-apple-macosx26.0",
        sdkPath: "/", sdkName: "macosx",
        appBinaryPath: root.appendingPathComponent("app").path,
        moduleSearchPaths: [root.path], extraCompilerFlags: [],
        sourceRoots: [root.path], bundleIdentifier: "dev.swift-ember.tests")

    let coordinator = PatchCoordinator(context: context, server: server,
                                       workDirectory: root.appendingPathComponent("patches"),
                                       deliver: { _ in image },
                                       // The tests have no built application,
                                       // so the module check would refuse
                                       // every edit before the stages they
                                       // are about.
                                       inventory: ModuleInventory(keys: ["Fixture": 1]))
    try await coordinator.primeBaselines(from: [root])

    let runtime = FakeRuntime(port: port)
    // Asserted, not assumed. Left unchecked, a slow connect made `request`
    // throw before sending, which used to poison -- so the tests that expect a
    // poison passed for the wrong reason and the ones that expect none failed,
    // a flake reporting the opposite of the truth.
    #expect(await runtime.connect(), "the fake runtime never connected", sourceLocation: sourceLocation)
    try runtime.send(type: "hello", payload: Hello(
        token: server.token,
        buildIdentity: context.identity, moduleName: "Fixture",
        processId: processId, loadedGenerations: [], buildMatchesProcess: true))
    try await eventually { server.currentSession != nil }
    #expect(server.currentSession != nil, "the handshake never completed", sourceLocation: sourceLocation)
    runtime.responder = { envelope in
        guard envelope.type == "loadPatch" else { return nil }
        return ("loadResult", try! JSONEncoder().encode(answer()))
    }

    return Harness(coordinator: coordinator, runtime: runtime, subject: subject,
                   root: root, server: server, identity: context.identity)
}

/// Answers every load with the generation it was asked for, as the runtime
/// does, so a session can apply more than one patch.
private let echoLoaded: @Sendable (Envelope) -> (type: String, payload: Data)? = { envelope in
    guard envelope.type == "loadPatch",
          let request = try? envelope.decode(LoadPatchRequest.self) else { return nil }
    let result = LoadPatchResult.loaded(generation: request.generation, durationMs: 1,
                                        registered: request.declarations.count, refreshed: nil)
    return ("loadResult", try! JSONEncoder().encode(result))
}

/// Another runtime for the same build: the same app redialling, or a relaunch.
///
/// `notify` stands for `watch`, which hands every admitted hello to the
/// coordinator. It does so from a task of its own, so the coordinator can hear
/// about the connect before or after a request in flight is settled; leaving
/// it out exercises the order where it has not heard yet.
private func connectRuntime(to h: Harness, processId: Int32,
                            responder: (@Sendable (Envelope) -> (type: String, payload: Data)?)? = echoLoaded,
                            notify: Bool = true,
                            sourceLocation: SourceLocation = #_sourceLocation) async throws -> FakeRuntime {
    let runtime = FakeRuntime(port: h.server.port)
    runtime.responder = responder
    #expect(await runtime.connect(), "the second runtime never connected", sourceLocation: sourceLocation)
    let hello = Hello(token: h.server.token, buildIdentity: h.identity, moduleName: "Fixture",
                      processId: processId, loadedGenerations: [], buildMatchesProcess: true)
    try runtime.send(type: "hello", payload: hello)
    try await eventually { h.server.currentSession?.hello.processId == processId }
    #expect(h.server.currentSession?.hello.processId == processId,
            "pid \(processId) never became the session", sourceLocation: sourceLocation)
    if notify { await h.coordinator.sessionDidConnect(hello: hello) }
    return runtime
}

/// Starts a save whose load the connected runtime receives and never answers,
/// and returns once the request has reached it.
///
/// The request goes out only after the patch is generated and compiled, which
/// on a three-core CI runner busy with other compilers took longer than ten
/// seconds. So this waits on a deadline long enough for that (as `eventually`
/// does), and when the request never comes it stops the test here: every check
/// after it is about a load in flight, and would only fail as a consequence.
private func saveWithTheLoadInFlight(_ h: Harness, body: String,
                                     sourceLocation: SourceLocation = #_sourceLocation) async throws -> Task<PatchCoordinator.Outcome, Never> {
    h.runtime.responder = nil
    try edit(h.subject, to: body)
    let coordinator = h.coordinator
    let subject = h.subject
    let outcome = Task { await coordinator.handle(change: subject) }
    let envelope = await h.runtime.waitForEnvelope(timeout: .seconds(120))
    if envelope?.type != "loadPatch" { outcome.cancel() }
    try #require(envelope?.type == "loadPatch", "the load request never reached the runtime",
                 sourceLocation: sourceLocation)
    return outcome
}

private func edit(_ url: URL, to body: String) throws {
    try "struct S { func f() -> String { \(body) } }"
        .write(to: url, atomically: true, encoding: .utf8)
}

@Test func consecutiveRuntimeLogsAreDeduplicatedPerProcess() async throws {
    let h = try await harness { .loaded(generation: 1, durationMs: 1,
                                        registered: 1, refreshed: nil) }
    let log = RuntimeLogMessage(level: .warning, message: "full rebuild required")

    #expect(await h.coordinator.reportToRuntime(log))
    #expect(await h.coordinator.reportToRuntime(log) == false)
    guard let envelope = await h.runtime.waitForEnvelope() else {
        Issue.record("the first log was not delivered")
        return
    }
    #expect(envelope.type == "runtimeLog")
    #expect(try envelope.decode(RuntimeLogMessage.self) == log)
    try await Task.sleep(for: .milliseconds(100))
    #expect(h.runtime.envelopes().count == 1)
}

// MARK: - Poisoned

@Test func aFailedLoadPoisonsTheSession() async throws {
    let h = try await harness { .failed(stage: .register, message: "dlopen: symbol not found") }

    try edit(h.subject, to: #""new""#)
    guard case .rejected(let error) = await h.coordinator.handle(change: h.subject) else {
        Issue.record("expected the load failure to be reported")
        return
    }
    #expect(error.stage == .register)
    try edit(h.subject, to: #""old""#)
    guard case .sessionUncertain(let cause) = await h.coordinator.handle(change: h.subject) else {
        Issue.record("reverting hid the uncertain session")
        return
    }
    #expect(cause.reason == error.reason)
    #expect(await h.coordinator.isUncertain, "a failure the runtime cannot vouch for leaves the process undescribable")
}

@Test func aPoisonedSessionRefusesLaterSavesWithoutExaminingThem() async throws {
    let h = try await harness { .failed(stage: .register, message: "dlopen: symbol not found") }
    try edit(h.subject, to: #""new""#)
    _ = await h.coordinator.handle(change: h.subject)
    #expect(await h.coordinator.isUncertain)

    try edit(h.subject, to: #""newer""#)
    guard case .sessionUncertain(let cause) = await h.coordinator.handle(change: h.subject) else {
        Issue.record("a poisoned session kept patching")
        return
    }
    #expect(cause.reason.contains("dlopen"), "the refusal has to carry the original failure")
}

@Test func onlyADifferentProcessClearsIt() async throws {
    let h = try await harness { .failed(stage: .register, message: "dlopen: symbol not found") }
    try edit(h.subject, to: #""new""#)
    _ = await h.coordinator.handle(change: h.subject)
    #expect(await h.coordinator.isUncertain)

    // The same process reconnecting is not a restart.
    await h.coordinator.sessionDidConnect(processId: 1)
    #expect(await h.coordinator.isUncertain, "a reconnect from the same pid must not clear it")

    // A different process proving UUIDs from an older session is not a valid
    // restart either.
    let identity = h.server.currentSession?.hello.buildIdentity ?? ""
    await h.coordinator.sessionDidConnect(hello: Hello(
        token: h.server.token, buildIdentity: identity, moduleName: "Fixture",
        processId: 2, loadedGenerations: [], expectedBuildUUIDs: ["stale"],
        buildMatchesProcess: true))
    #expect(await h.coordinator.isUncertain, "an old-build process must not clear it")

    // A different pid is evidence of a new process.
    await h.coordinator.sessionDidConnect(processId: 2)
    #expect(await h.coordinator.isUncertain == false)

    try edit(h.subject, to: #""newest""#)
    if case .sessionUncertain = await h.coordinator.handle(change: h.subject) {
        Issue.record("still refusing after the app restarted")
    }
}

// MARK: - Which process a failure is about

/// The runtime redials a second after its socket drops. A crash mid-load is
/// the one case where that is not the same thing as recovery, so the pid that
/// received the request has to be the one recorded -- not whatever the session
/// says after the disconnect has already cleared it.
@Test func aDisconnectMidLoadStaysPoisonedWhenTheSameProcessRedials() async throws {
    let h = try await harness { .loaded(generation: 1, durationMs: 1, registered: 1, refreshed: nil) }
    let outcome = try await saveWithTheLoadInFlight(h, body: #""new""#)
    h.runtime.disconnect()

    guard case .rejected(let error) = await outcome.value else {
        Issue.record("expected the disconnect to be reported")
        return
    }
    #expect(error.recovery == .restart)
    #expect(await h.coordinator.isUncertain)

    let redialled = try await connectRuntime(to: h, processId: 1)
    #expect(await h.coordinator.isUncertain, "the same pid redialling is not a restart")

    try edit(h.subject, to: #""newer""#)
    guard case .sessionUncertain = await h.coordinator.handle(change: h.subject) else {
        Issue.record("patching resumed on the process that may hold half a patch")
        return
    }
    #expect(redialled.envelopes().isEmpty, "nothing may be sent to the undescribable process")
}

@Test func aDifferentProcessAfterADisconnectMidLoadResumesPatching() async throws {
    let h = try await harness { .loaded(generation: 1, durationMs: 1, registered: 1, refreshed: nil) }
    let outcome = try await saveWithTheLoadInFlight(h, body: #""new""#)
    h.runtime.disconnect()
    _ = await outcome.value
    #expect(await h.coordinator.isUncertain)

    let relaunched = try await connectRuntime(to: h, processId: 2)
    #expect(await h.coordinator.isUncertain == false)

    try edit(h.subject, to: #""newer""#)
    guard case .applied = await h.coordinator.handle(change: h.subject) else {
        Issue.record("a relaunched process was still refused")
        return
    }
    #expect(relaunched.envelopes().contains { $0.type == "loadPatch" })
}

/// A relaunch that connects while the old process still owes an answer
/// replaces the session, which fails the request. The failure is about the old
/// process; the new one is exactly what the build says it is.
@Test(arguments: [true, false])
func aProcessThatReplacesTheSessionMidLoadIsNotRefused(coordinatorHeardOfIt: Bool) async throws {
    let h = try await harness { .loaded(generation: 1, durationMs: 1, registered: 1, refreshed: nil) }
    let outcome = try await saveWithTheLoadInFlight(h, body: #""new""#)
    let replacement = try await connectRuntime(to: h, processId: 2, notify: coordinatorHeardOfIt)

    guard case .rejected(let error) = await outcome.value else {
        Issue.record("expected the superseded request to fail")
        return
    }
    #expect(error.recovery == .restart)
    #expect(await h.coordinator.isUncertain == false,
            "the process that replaced the one holding the request must not be refused")

    try edit(h.subject, to: #""newer""#)
    guard case .applied = await h.coordinator.handle(change: h.subject) else {
        Issue.record("the new process was refused")
        return
    }
    #expect(replacement.envelopes().contains { $0.type == "loadPatch" })
}

/// A wrong answer is attributed to the process that gave it, whatever has
/// connected by the time the daemon reads it.
@Test func aWrongAnswerPoisonsTheProcessThatGaveIt() async throws {
    let h = try await harness { .loaded(generation: 99, durationMs: 1, registered: 1, refreshed: nil) }
    try edit(h.subject, to: #""new""#)
    guard case .rejected(let error) = await h.coordinator.handle(change: h.subject) else {
        Issue.record("expected the mismatched generation to be refused")
        return
    }
    #expect(error.stage == .register)
    await h.coordinator.sessionDidConnect(processId: 1)
    #expect(await h.coordinator.isUncertain)
    await h.coordinator.sessionDidConnect(processId: 2)
    #expect(await h.coordinator.isUncertain == false)
}

// MARK: - A relaunched process

/// A relaunched app starts from the built binary with none of this session's
/// patches. Saving the same contents again has to send them again, rather
/// than be dropped as "no change" against baselines that describe the process
/// that went away.
@Test func aRelaunchedProcessGetsTheEarlierChangeAgainWithTheNextSave() async throws {
    let h = try await harness { .loaded(generation: 1, durationMs: 1, registered: 1, refreshed: nil) }
    h.runtime.responder = echoLoaded
    try edit(h.subject, to: #""new""#)
    guard case .applied = await h.coordinator.handle(change: h.subject) else {
        Issue.record("the first patch did not apply")
        return
    }

    let relaunched = try await connectRuntime(to: h, processId: 2)
    let restart = await h.coordinator.takeProcessRestart()
    #expect(restart?.processId == 2)
    #expect(restart?.previousProcessId == 1)
    #expect(restart?.pending.map(\.lastPathComponent) == ["S.swift"])
    #expect(await h.coordinator.takeProcessRestart() == nil, "said once, not on every call")
    try await Task.sleep(for: .milliseconds(100))
    #expect(relaunched.envelopes().isEmpty, "a relaunch alone must not reload anything")

    // The same contents saved again, as an editor does on every save.
    try edit(h.subject, to: #""new""#)
    guard case .applied(_, let declarations, _, _, _, _, _, _) = await h.coordinator.handle(change: h.subject) else {
        Issue.record("the change applied to the previous process was not sent to the new one")
        return
    }
    #expect(declarations.count == 1)
    let request = try #require(relaunched.envelopes().first { $0.type == "loadPatch" })
    #expect(try request.decode(LoadPatchRequest.self).declarations == declarations)
}

/// The save can reach the coordinator before the connect does: `watch` hands
/// the hello over from a task of its own. The save has to notice the new
/// process itself, or it compares against the previous process's baselines
/// and drops the save as "no change".
@Test func aSaveThatArrivesBeforeTheConnectStillSendsEverything() async throws {
    let h = try await harness { .loaded(generation: 1, durationMs: 1, registered: 1, refreshed: nil) }
    h.runtime.responder = echoLoaded
    try edit(h.subject, to: #""new""#)
    guard case .applied = await h.coordinator.handle(change: h.subject) else {
        Issue.record("the first patch did not apply")
        return
    }

    let relaunched = try await connectRuntime(to: h, processId: 2, notify: false)
    try edit(h.subject, to: #""new""#)
    let outcome = await h.coordinator.handle(change: h.subject)
    guard case .applied(_, let declarations, _, _, _, _, _, _) = outcome else {
        Issue.record("the relaunched process did not get the earlier change: \(outcome)")
        return
    }
    #expect(declarations.count == 1)
    #expect(relaunched.envelopes().contains { $0.type == "loadPatch" })
    #expect(await h.coordinator.takeProcessRestart()?.pending.map(\.lastPathComponent) == ["S.swift"])
}

@Test func theSameProcessReconnectingChangesNothing() async throws {
    let h = try await harness { .loaded(generation: 1, durationMs: 1, registered: 1, refreshed: nil) }
    h.runtime.responder = echoLoaded
    try edit(h.subject, to: #""new""#)
    guard case .applied = await h.coordinator.handle(change: h.subject) else {
        Issue.record("the first patch did not apply")
        return
    }
    h.runtime.disconnect()
    try await eventually { !h.coordinatorServerHasSession }

    let redialled = try await connectRuntime(to: h, processId: 1)
    #expect(await h.coordinator.takeProcessRestart() == nil)
    try edit(h.subject, to: #""new""#)
    guard case .unchanged = await h.coordinator.handle(change: h.subject) else {
        Issue.record("a reconnect of the same process is not a relaunch")
        return
    }
    #expect(redialled.envelopes().isEmpty)
}

/// Run both ways: told of the connect, and finding it only when the save
/// arrives, which switches the described process inside `handle`.
@Test(arguments: [true, false])
func aNewProcessBeforeAnyPatchSaysNothing(coordinatorHeardOfIt: Bool) async throws {
    let h = try await harness { .loaded(generation: 1, durationMs: 1, registered: 1, refreshed: nil) }
    let relaunched = try await connectRuntime(to: h, processId: 2, notify: coordinatorHeardOfIt)
    #expect(await h.coordinator.takeProcessRestart() == nil)

    try edit(h.subject, to: #""new""#)
    guard case .applied = await h.coordinator.handle(change: h.subject) else {
        Issue.record("an ordinary first save stopped applying")
        return
    }
    #expect(await h.coordinator.takeProcessRestart() == nil)
    #expect(relaunched.envelopes().count == 1)
}

/// A relaunch noticed while an answer is outstanding: the answer, even a
/// successful one, is about a process the coordinator no longer describes.
@Test func anAnswerThatArrivesAfterARelaunchIsNotRecorded() async throws {
    let h = try await harness { .loaded(generation: 1, durationMs: 1, registered: 1, refreshed: nil) }
    h.runtime.responder = echoLoaded
    try edit(h.subject, to: #""new""#)
    guard case .applied = await h.coordinator.handle(change: h.subject) else {
        Issue.record("the first patch did not apply")
        return
    }

    h.runtime.responder = nil
    try edit(h.subject, to: #""newer""#)
    let coordinator = h.coordinator
    let subject = h.subject
    let outcome = Task { await coordinator.handle(change: subject) }
    // As long as `saveWithTheLoadInFlight` allows: the request follows a compile.
    try await eventually(timeout: .seconds(120)) { h.runtime.envelopes().filter { $0.type == "loadPatch" }.count == 2 }
    let pending = try #require(h.runtime.envelopes().last { $0.type == "loadPatch" })

    // What `watch` does on a relaunch's hello, landing while the request is
    // outstanding.
    await h.coordinator.sessionDidConnect(processId: 2)
    try h.runtime.send(type: "loadResult",
                       payload: LoadPatchResult.loaded(generation: 2, durationMs: 1,
                                                       registered: 1, refreshed: nil),
                       requestId: pending.requestId)
    guard case .rejected(let error) = await outcome.value else {
        Issue.record("an answer from before the relaunch was recorded as applied")
        return
    }
    #expect(error.reason.contains("relaunched"))
    #expect(await h.coordinator.isUncertain == false)

    let relaunched = try await connectRuntime(to: h, processId: 2)
    guard case .applied = await h.coordinator.handle(change: h.subject) else {
        Issue.record("the pending change was not applied to the relaunched process")
        return
    }
    #expect(relaunched.envelopes().contains { $0.type == "loadPatch" })
}

/// The same race before anything was applied. There is nothing to restore,
/// but the answer still describes a process the coordinator no longer does.
@Test func aFirstAnswerThatArrivesAfterARelaunchIsNotRecorded() async throws {
    let h = try await harness { .loaded(generation: 1, durationMs: 1, registered: 1, refreshed: nil) }
    let outcome = try await saveWithTheLoadInFlight(h, body: #""new""#)
    let pending = try #require(h.runtime.envelopes().last { $0.type == "loadPatch" })

    await h.coordinator.sessionDidConnect(processId: 2)
    try h.runtime.send(type: "loadResult",
                       payload: LoadPatchResult.loaded(generation: 1, durationMs: 1,
                                                       registered: 1, refreshed: nil),
                       requestId: pending.requestId)
    guard case .rejected(let error) = await outcome.value else {
        Issue.record("an answer from before the relaunch was recorded as applied")
        return
    }
    #expect(error.reason.contains("relaunched"))
    #expect(await h.coordinator.isUncertain == false)
    #expect(await h.coordinator.takeProcessRestart() == nil, "nothing had been applied, so there is nothing to announce")

    let relaunched = try await connectRuntime(to: h, processId: 2)
    guard case .applied = await h.coordinator.handle(change: h.subject) else {
        Issue.record("the change was not applied to the relaunched process")
        return
    }
    #expect(relaunched.envelopes().contains { $0.type == "loadPatch" })
}

/// A file created after the build exists in the process only through a patch.
/// After a relaunch it is again a file the process has never seen.
@Test func aFileCreatedAfterTheBuildIsPendingAgainAfterARelaunch() async throws {
    let h = try await harness { .loaded(generation: 1, durationMs: 1, registered: 1, refreshed: nil) }
    h.runtime.responder = echoLoaded
    let added = h.root.appendingPathComponent("Added.swift")
    try #"func helper() -> String { "helper" }"#
        .write(to: added, atomically: true, encoding: .utf8)
    try edit(h.subject, to: "helper()")
    let first = await h.coordinator.handle(changes: [h.subject, added], added: [added])
    guard case .applied(_, _, let carried, _, _, _, _, _) = first else {
        Issue.record("the batch with a new file did not apply: \(first)")
        return
    }
    #expect(carried.count == 1)
    #expect(await h.coordinator.hasBaseline(for: added))

    let relaunched = try await connectRuntime(to: h, processId: 2)
    #expect(await h.coordinator.takeProcessRestart()?.pending.map(\.lastPathComponent)
            == ["Added.swift", "S.swift"])
    #expect(await h.coordinator.hasBaseline(for: added) == false,
            "the relaunched process has never contained the new file")

    guard case .applied(_, _, let carriedAgain, _, _, _, _, _) = await h.coordinator.handle(change: h.subject) else {
        Issue.record("the pending batch was not applied to the relaunched process")
        return
    }
    #expect(carriedAgain == carried)
    #expect(relaunched.envelopes().contains { $0.type == "loadPatch" })
}

/// A process of a binary built after the baselines were taken is not a
/// relaunch of this build: the automatic rebuild's replacement connects before
/// the rebuilt baseline is adopted, and must not be announced as one.
@Test func aProcessOfAnotherBinaryIsNotTakenForARelaunch() async throws {
    let h = try await harness { .loaded(generation: 1, durationMs: 1, registered: 1, refreshed: nil) }
    h.runtime.responder = echoLoaded
    try edit(h.subject, to: #""new""#)
    guard case .applied = await h.coordinator.handle(change: h.subject) else {
        Issue.record("the first patch did not apply")
        return
    }

    // The rebuild replaces the binary the harness links against.
    try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"),
                                     to: h.root.appendingPathComponent("app"))
    let rebuilt = BuildUUID.read(from: h.root.appendingPathComponent("app").path)
    #expect(!rebuilt.isEmpty)
    let replacement = FakeRuntime(port: h.server.port)
    #expect(await replacement.connect())
    let hello = Hello(token: h.server.token, buildIdentity: h.identity, moduleName: "Fixture",
                      processId: 2, loadedGenerations: [], expectedBuildUUIDs: rebuilt,
                      buildMatchesProcess: true)
    try replacement.send(type: "hello", payload: hello)
    try await eventually { h.server.currentSession?.hello.processId == 2 }
    await h.coordinator.sessionDidConnect(hello: hello)
    #expect(await h.coordinator.takeProcessRestart() == nil)
}

/// After an automatic rebuild the binary contains every source, so a later
/// relaunch restores the rebuilt text and not the text of the first build.
@Test func aRelaunchAfterARebuildRestoresTheRebuiltBaseline() async throws {
    let h = try await harness { .loaded(generation: 1, durationMs: 1, registered: 1, refreshed: nil) }
    h.runtime.responder = echoLoaded
    try edit(h.subject, to: #""new""#)
    guard case .applied = await h.coordinator.handle(change: h.subject) else {
        Issue.record("the first patch did not apply")
        return
    }

    let rebuilt = try await h.coordinator.captureSources(
        from: [h.root], excluding: SourcePathFilter(), ignoring: SourcePathFilter())
    await h.coordinator.resetAfterRebuild(to: rebuilt)
    let second = try await connectRuntime(to: h, processId: 2)
    #expect(await h.coordinator.takeProcessRestart() == nil, "the rebuilt process already has the change")
    guard case .unchanged = await h.coordinator.handle(change: h.subject) else {
        Issue.record("the rebuilt text was sent again")
        return
    }

    try edit(h.subject, to: #""newer""#)
    guard case .applied = await h.coordinator.handle(change: h.subject) else {
        Issue.record("the edit after the rebuild did not apply")
        return
    }
    #expect(second.envelopes().contains { $0.type == "loadPatch" })

    let third = try await connectRuntime(to: h, processId: 3)
    #expect(await h.coordinator.takeProcessRestart()?.pending.map(\.lastPathComponent) == ["S.swift"])
    guard case .applied = await h.coordinator.handle(change: h.subject) else {
        Issue.record("the change since the rebuild was not sent to the relaunched process")
        return
    }
    #expect(third.envelopes().contains { $0.type == "loadPatch" })
}

// MARK: - Not poisoned

@Test func aRuntimeThatDeclinesDoesNotPoison() async throws {
    // `.rejected` is the runtime saying it loaded nothing. The process is
    // exactly where it was, and demanding a relaunch would be wrong.
    let h = try await harness { .rejected(reason: "build identity does not match") }

    try edit(h.subject, to: #""new""#)
    guard case .rejected(let error) = await h.coordinator.handle(change: h.subject) else {
        Issue.record("expected a refusal")
        return
    }
    #expect(error.recovery == .rebuild)
    #expect(await h.coordinator.isUncertain == false)
}

@Test func aClassifierRefusalDoesNotPoison() async throws {
    // Never reaches the process at all. Poisoning here would make an ordinary
    // "add a stored property" edit demand a relaunch.
    let h = try await harness { .loaded(generation: 1, durationMs: 1, registered: 1, refreshed: nil) }

    try "struct S { var added = 1\n func f() -> String { \"old\" } }"
        .write(to: h.subject, atomically: true, encoding: .utf8)
    guard case .rejected(let error) = await h.coordinator.handle(change: h.subject) else {
        Issue.record("expected the classifier to refuse a new stored property")
        return
    }
    #expect(error.stage == .classify)
    #expect(await h.coordinator.isUncertain == false)
}

@Test func aSuccessfulLoadLeavesTheSessionUsable() async throws {
    let h = try await harness { .loaded(generation: 1, durationMs: 1, registered: 1, refreshed: nil) }

    try edit(h.subject, to: #""new""#)
    guard case .applied = await h.coordinator.handle(change: h.subject) else {
        Issue.record("expected the patch to be applied")
        return
    }
    #expect(await h.coordinator.isUncertain == false)
}

@Test func savingWithNoAppRunningDoesNotPoison() async throws {
    // The everyday case: the daemon is up, the app is not. The request never
    // leaves the daemon, so the app -- whenever it launches -- is exactly what
    // it was built as. Poisoning here told the developer their process was
    // undescribable when there was no process, and then hid every later
    // classify and compile error behind that message.
    let h = try await harness { .loaded(generation: 1, durationMs: 1, registered: 1, refreshed: nil) }
    h.runtime.disconnect()
    try await eventually { !h.coordinatorServerHasSession }

    try edit(h.subject, to: #""new""#)
    guard case .rejected(let error) = await h.coordinator.handle(change: h.subject) else {
        Issue.record("expected a refusal with nothing connected")
        return
    }
    #expect(error.stage == .load)
    #expect(await h.coordinator.isUncertain == false, "nothing was sent, so nothing is uncertain")
}

@Test func aRuntimeFailureThatTouchedNothingDoesNotPoison() async throws {
    // TRANSFER and LOAD are the stages the runtime uses when it knows nothing
    // took effect: a missing image was never opened, and dlopen unmaps an
    // image it could not finish binding.
    for stage in [Stage.transfer, Stage.load] {
        let h = try await harness { .failed(stage: stage, message: "no image at /tmp/x") }
        try edit(h.subject, to: #""new""#)
        guard case .rejected(let error) = await h.coordinator.handle(change: h.subject) else {
            Issue.record("expected a refusal for \(stage)")
            continue
        }
        #expect(error.stage == stage)
        #expect(await h.coordinator.isUncertain == false,
                "\(stage) means the runtime did not touch the process")
    }
}

@Test func aPatchBuiltForAnotherBinaryIsRefusedByTheRuntime() async throws {
    // Not a coordinator test: this is the runtime's own check, and until it
    // existed `.rejected` was unreachable, so the rule that some failures do
    // not poison had nothing real behind it. DESIGN.md section 6.3.
    let h = try await harness { .loaded(generation: 1, durationMs: 1, registered: 1, refreshed: nil) }

    // The fake stands in for a runtime that compares identities, which the
    // real one now does before calling dlopen.
    h.runtime.responder = { envelope in
        guard envelope.type == "loadPatch",
              let request = try? envelope.decode(LoadPatchRequest.self) else { return nil }
        let result: LoadPatchResult = request.buildIdentity == "something else"
            ? .loaded(generation: request.generation, durationMs: 1, registered: 1, refreshed: nil)
            : .rejected(reason: "the patch was built for a different binary")
        return ("loadResult", try! JSONEncoder().encode(result))
    }

    try edit(h.subject, to: #""new""#)
    guard case .rejected(let error) = await h.coordinator.handle(change: h.subject) else {
        Issue.record("expected the runtime's refusal to surface")
        return
    }
    #expect(error.recovery == .rebuild)
    #expect(await h.coordinator.isUncertain == false)
}

/// The check the identity comparison could never make.
///
/// Module, triple, SDK and compiler version are all equal for a running app and
/// for a newer build of the same sources, so the old comparison passed. The
/// linker's UUID is not, and only the process can say which one it is running.
@Test func aProcessRunningAnOlderBuildIsRefused() async throws {
    let h = try await harness { .loaded(generation: 1, durationMs: 1, registered: 1, refreshed: nil) }

    h.runtime.responder = { envelope in
        guard envelope.type == "loadPatch",
              let request = try? envelope.decode(LoadPatchRequest.self) else { return nil }
        // What the real runtime does: look for one of these among its own
        // loaded images, and find none.
        let matched = request.buildUUIDs.contains("00000000-0000-0000-0000-00000000FFFF")
        let result: LoadPatchResult = matched
            ? .loaded(generation: request.generation, durationMs: 1, registered: 1, refreshed: nil)
            : .rejected(reason: "this process is not running the binary the patch was linked against")
        return ("loadResult", try! JSONEncoder().encode(result))
    }

    try edit(h.subject, to: #""new""#)
    guard case .rejected(let error) = await h.coordinator.handle(change: h.subject) else {
        Issue.record("expected the runtime's refusal to surface")
        return
    }
    #expect(error.reason.contains("not running the binary"))
    // Declined before anything was opened, so the session stays describable.
    #expect(error.recovery == .rebuild)
    #expect(await h.coordinator.isUncertain == false)
}

@Test func everyArchitectureSliceContributesAUUID() {
    // A Simulator binary is universal and each slice has a different UUID.
    // Reading only the first gave the x86_64 one while the process ran arm64,
    // which would have refused every patch ever sent.
    let uuids = BuildUUID.read(from: "/usr/bin/true")
    #expect(!uuids.isEmpty)
    #expect(Set(uuids).count == uuids.count, "slices must not report the same UUID")
    for uuid in uuids {
        #expect(UUID(uuidString: uuid) != nil, "not a UUID: \(uuid)")
    }
}

@Test func aBinaryThatCannotBeReadContributesNoUUID() {
    #expect(BuildUUID.read(from: "/nonexistent/binary").isEmpty)
}

/// FR-13's case: the image registered fewer replacements than the patch
/// generated, so the patch did less than it said and the process can no longer
/// be described.
@Test func registeringFewerReplacementsThanGeneratedEndsTheSession() async throws {
    let h = try await harness { .loaded(generation: 1, durationMs: 1, registered: 0, refreshed: nil) }
    try edit(h.subject, to: #""new""#)
    guard case .rejected(let error) = await h.coordinator.handle(change: h.subject) else {
        Issue.record("expected a REGISTER failure")
        return
    }
    #expect(error.stage == .register)
    #expect(error.recovery == .restart)
    #expect(await h.coordinator.isUncertain)
}

/// More than generated is a different thing. A patch cannot register a
/// replacement it does not contain, so a count above the expected one says the
/// reader misread the image -- and ending the session every time a toolchain
/// moves a field is not a trade worth making. The reload stands, unverified.
@Test func registeringMoreThanGeneratedIsUnverifiedRatherThanFatal() async throws {
    let h = try await harness { .loaded(generation: 1, durationMs: 1, registered: 99, refreshed: nil) }
    try edit(h.subject, to: #""new""#)
    guard case .applied(_, _, _, let verified, _, _, _, _) = await h.coordinator.handle(change: h.subject) else {
        Issue.record("expected the reload to stand")
        return
    }
    #expect(verified == false)
    #expect(await h.coordinator.isUncertain == false)
}

/// A count the runtime could not read at all. The check that cannot run must
/// not become a refusal.
@Test func anUnreadableCountIsReportedRatherThanRefused() async throws {
    let h = try await harness { .loaded(generation: 1, durationMs: 1, registered: nil, refreshed: nil) }
    try edit(h.subject, to: #""new""#)
    guard case .applied(_, _, _, let verified, _, _, _, _) = await h.coordinator.handle(change: h.subject) else {
        Issue.record("expected the reload to stand")
        return
    }
    #expect(verified == false)
    #expect(await h.coordinator.isUncertain == false)
}

// MARK: - One-shot lifecycle

/// A method that has already run is named, so the developer is not left
/// staring at a screen that did not change.
///
/// Name-based, and the fixture says so: a plain Swift class, no `NSObject`,
/// no `override`, nothing UIKit. That is the rule --- anything called
/// `viewDidLoad` on a type earns the note --- and it is what makes the two
/// exclusions below worth testing.
///
/// The reload itself stands: the body really is replaced, and every instance
/// created from now on runs it. What must not happen is silence, which is the
/// same standard `some View` is refused under.
@Test func aReplacedViewDidLoadIsCalledOutAsAlreadyRun() async throws {
    let before = "class Screen { func viewDidLoad() { print(\"old\") } }"
    let h = try await harness(answering: { .loaded(generation: 1, durationMs: 1, registered: 1, refreshed: nil) },
                              source: before)
    try before.replacingOccurrences(of: "\"old\"", with: "\"new\"")
        .write(to: h.subject, atomically: true, encoding: .utf8)

    guard case .applied(_, _, _, _, _, _, let oneShot, _) = await h.coordinator.handle(change: h.subject) else {
        Issue.record("expected the reload to stand")
        return
    }
    #expect(oneShot == [OneShotNote(name: "Screen.viewDidLoad()", scope: .instance)])
}

/// And an ordinary method is not, so the note means something when it appears.
@Test func anOrdinaryMethodIsNotCalledOutAsAlreadyRun() async throws {
    let h = try await harness { .loaded(generation: 1, durationMs: 1, registered: 1, refreshed: nil) }
    try edit(h.subject, to: #""new""#)
    guard case .applied(_, _, _, _, _, _, let oneShot, _) = await h.coordinator.handle(change: h.subject) else {
        Issue.record("expected the reload to stand")
        return
    }
    #expect(oneShot.isEmpty)
}

/// A *property* called `viewDidLoad` must not be named.
///
/// It is re-read on every access, so "nothing calls it again" would be the
/// reverse of the truth --- the same kind of lie the note exists to prevent,
/// pointed the other way.
///
/// What keeps it out is the spelling: every entry in `oneShotLifecycleTargets`
/// carries its parentheses and a property's replacement target is the bare
/// name. That is a quiet invariant, so `everyOneShotTargetIsSpelledAsAFunction`
/// pins it directly and this case pins the behaviour it produces.
@Test func aPropertyNamedLikeALifecycleMethodIsNotCalledOut() async throws {
    let before = "class Screen { var viewDidLoad: Int { 1 } }"
    let h = try await harness(answering: { .loaded(generation: 1, durationMs: 1, registered: 1, refreshed: nil) },
                              source: before)
    try before.replacingOccurrences(of: "{ 1 }", with: "{ 2 }")
        .write(to: h.subject, atomically: true, encoding: .utf8)

    guard case .applied(_, let declarations, _, _, _, _, let oneShot, _) = await h.coordinator.handle(change: h.subject) else {
        Issue.record("expected the reload to stand")
        return
    }
    #expect(declarations.count == 1, "the property should still be reloaded")
    #expect(oneShot.isEmpty)
}

/// Nor a top-level function: the advice names a type, and there is none.
@Test func aTopLevelFunctionNamedLikeALifecycleMethodIsNotCalledOut() async throws {
    let before = #"func viewDidLoad() -> String { "old" }"#
    let h = try await harness(answering: { .loaded(generation: 1, durationMs: 1, registered: 1, refreshed: nil) },
                              source: before)
    try before.replacingOccurrences(of: #""old""#, with: #""new""#)
        .write(to: h.subject, atomically: true, encoding: .utf8)

    guard case .applied(_, let declarations, _, _, _, _, let oneShot, _) = await h.coordinator.handle(change: h.subject) else {
        Issue.record("expected the reload to stand")
        return
    }
    #expect(declarations.count == 1)
    #expect(oneShot.isEmpty)
}

/// The strongest one-shot there is: an application is launched once per
/// process, so this one provably never runs again. Matched by its argument
/// labels, since the name alone is just `application`.
@Test func anAppDelegateLaunchMethodIsCalledOutAsAlreadyRun() async throws {
    let before = """
        class Delegate {
            func application(_ app: Int, didFinishLaunchingWithOptions options: Int) -> Bool { true }
        }
        """
    let h = try await harness(answering: { .loaded(generation: 1, durationMs: 1, registered: 1, refreshed: nil) },
                              source: before)
    try before.replacingOccurrences(of: "{ true }", with: "{ false }")
        .write(to: h.subject, atomically: true, encoding: .utf8)

    guard case .applied(_, _, _, _, _, _, let oneShot, _) = await h.coordinator.handle(change: h.subject) else {
        Issue.record("expected the reload to stand")
        return
    }
    #expect(oneShot == [OneShotNote(
        name: "Delegate.application(_:didFinishLaunchingWithOptions:) (Int,Int)",
        // Not `.instance`: there is one delegate per process, and a relaunched
        // process starts from the built binary with no patch loaded, so the
        // advice that tells you to make another one would not work.
        scope: .process)])
}

/// The invariant that keeps properties out of the one-shot note.
///
/// A property's replacement target is the bare name, so an entry spelled with
/// its parentheses cannot match one. Nothing in `oneShotLifecycleMethods` says
/// that --- it falls out of how the entries are written --- so a later entry
/// added without parentheses would silently reopen the case the test above
/// exists for, and every test would still pass.
@Test func everyOneShotTargetIsSpelledAsAFunction() {
    for target in PatchCoordinator.oneShotLifecycleTargets.keys {
        #expect(target.hasSuffix(")") && target.contains("("),
                "\(target) would match a property of the same name")
    }
}
