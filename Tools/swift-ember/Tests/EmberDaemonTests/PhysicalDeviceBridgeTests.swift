import Foundation
import Testing
import EmberCore
@testable import EmberDaemon

private struct TestDeviceLoadReply: Codable {
    let result: LoadPatchResult
    let processId: Int32
}

private struct TestDeviceLoadCommand: Codable {
    let token: String
    let request: LoadPatchRequest
    let expiresAt: Date
}

private struct TestDeviceRuntimeLogCommand: Codable {
    let token: String
    let log: RuntimeLogMessage
    let expiresAt: Date
}

private struct TestDeviceStatus: Codable {
    let protocolVersion: Int
    let token: String
    let buildIdentity: String
    let processId: Int32
    let loadedGenerations: [UInt64]
    let expectedBuildUUIDs: [String]
    let buildMatchesProcess: Bool
}

private final class DeviceCommandRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedCalls: [(String, [String])] = []
    var calls: [(String, [String])] { lock.withLock { recordedCalls } }
    var appTeam = "TEAM"
    var patchTeam = "TEAM"
    /// devicectl output to fail a `copy to` with, keyed by the exact
    /// destination argument. Empty when every copy succeeds.
    var copyToFailures: [String: String] = [:]
    var requestToken: String?
    private var recordedRuntimeLog: RuntimeLogMessage?
    private var recordedRuntimeLogs: [RuntimeLogMessage] = []
    private var recordedRuntimeLogToken: String?
    private var runtimeLogTransfersStarted = 0
    private var runtimeLogDelay: TimeInterval = 0
    private var runtimeLogGate: DispatchSemaphore?
    var runtimeLog: RuntimeLogMessage? { lock.withLock { recordedRuntimeLog } }
    var runtimeLogs: [RuntimeLogMessage] { lock.withLock { recordedRuntimeLogs } }
    var runtimeLogToken: String? { lock.withLock { recordedRuntimeLogToken } }
    var startedRuntimeLogTransfers: Int { lock.withLock { runtimeLogTransfersStarted } }
    private var response: Data?
    var status: Data?
    var replyProcess: Int32 = 42
    var loadResult: LoadPatchResult?
    var loseReply = false
    var polledForReply: Bool {
        calls.contains { $0.1.contains { $0.contains("SpliceResponses/") } }
    }
    private var replyHeld = false
    func holdReply(_ held: Bool) { lock.withLock { replyHeld = held } }

    func delayRuntimeLogs(by interval: TimeInterval) {
        lock.withLock { runtimeLogDelay = interval }
    }

    /// Holds every runtime-log transfer at its start until
    /// `releaseRuntimeLogs()`, so a test can queue messages behind one that is
    /// known to be in progress without guessing how long it takes.
    func holdRuntimeLogs() {
        lock.withLock { runtimeLogGate = DispatchSemaphore(value: 0) }
    }

    func releaseRuntimeLogs() {
        lock.withLock { runtimeLogGate }?.signal()
    }

    func run(_ executable: String, _ arguments: [String]) throws -> Subprocess.Result {
        lock.withLock { recordedCalls.append((executable, arguments)) }

        if executable == "/usr/bin/codesign", arguments.first == "-d" {
            let path = arguments.last ?? ""
            let team = path.contains("Patch_") ? patchTeam : appTeam
            return .init(exitCode: 0, combinedOutput: "TeamIdentifier=\(team)\n")
        }
        if executable == "/usr/bin/codesign" {
            return .init(exitCode: 0, combinedOutput: "")
        }

        if arguments.prefix(4) == ["devicectl", "device", "copy", "to"],
           let destination = value(after: "--destination", in: arguments),
           let failure = lock.withLock({ copyToFailures[destination] }) {
            return .init(exitCode: 1, combinedOutput: failure)
        }

        if let destination = value(after: "--destination", in: arguments),
           destination == "Documents/SpliceRequests",
           let source = value(after: "--source", in: arguments),
           let file = try FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: source), includingPropertiesForKeys: nil).first {
            let request = try JSONDecoder().decode(Envelope.self, from: Data(contentsOf: file))
            if request.type == "runtimeLog" {
                let command = try request.decode(TestDeviceRuntimeLogCommand.self)
                let (delay, gate) = lock.withLock { () -> (TimeInterval, DispatchSemaphore?) in
                    runtimeLogTransfersStarted += 1
                    return (runtimeLogDelay, runtimeLogGate)
                }
                if let gate {
                    // Bounded, so a test that fails before releasing does not
                    // leave the bridge's queue blocked for the rest of the run.
                    _ = gate.wait(timeout: .now() + 120)
                    gate.signal()
                }
                if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                lock.withLock {
                    recordedRuntimeLog = command.log
                    recordedRuntimeLogs.append(command.log)
                    recordedRuntimeLogToken = command.token
                }
            } else {
                requestToken = try request.decode(TestDeviceLoadCommand.self).token
                let result = loadResult ?? LoadPatchResult.loaded(generation: 1, durationMs: 2,
                                                    registered: 1, refreshed: "layout")
                let deviceReply = TestDeviceLoadReply(result: result, processId: replyProcess)
                let reply = try Envelope(type: "loadResult", requestId: request.requestId,
                                         payload: deviceReply)
                response = try JSONEncoder().encode(reply)
            }
        }

        if arguments.prefix(4) == ["devicectl", "device", "copy", "from"],
           let destination = value(after: "--destination", in: arguments),
           let source = value(after: "--source", in: arguments) {
            if loseReply && source.contains("SpliceResponses") {
                throw EmberError(stage: .load, subject: "patch", reason: "lost reply", recovery: .restart)
            }
            // Leave the reply unavailable until the test completes the heartbeat.
            if source.contains("SpliceResponses"), lock.withLock({ replyHeld }) {
                return .init(exitCode: 1, combinedOutput: "reply pending")
            }
            let data = source.hasSuffix("splice-device-status.json") ? status : response
            if let data { try data.write(to: URL(fileURLWithPath: destination), options: .atomic) }
        }
        return .init(exitCode: 0, combinedOutput: "")
    }

    private func value(after flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }
}

@Test func onlyCurrentSessionStatusIdentifiesAConnectedProcess() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("device-status-\(UUID().uuidString)", isDirectory: true)
    let recorder = DeviceCommandRecorder()
    let context = deviceContext()
    let bridge = PhysicalDeviceBridge(context: context, workDirectory: root,
                                      runner: recorder.run)
    try bridge.writeSession(token: "current", buildIdentity: context.identity,
                            buildUUIDs: ["uuid"])

    recorder.status = try JSONEncoder().encode(TestDeviceStatus(
        protocolVersion: EmberProtocol.version, token: "old",
        buildIdentity: context.identity, processId: 10,
        loadedGenerations: [], expectedBuildUUIDs: ["uuid"], buildMatchesProcess: true))
    #expect(bridge.connectedProcess() == nil)

    recorder.status = try JSONEncoder().encode(TestDeviceStatus(
        protocolVersion: EmberProtocol.version, token: "current",
        buildIdentity: context.identity, processId: 10,
        loadedGenerations: [], expectedBuildUUIDs: ["stale"], buildMatchesProcess: true))
    #expect(bridge.connectedProcess() == nil)

    recorder.status = try JSONEncoder().encode(TestDeviceStatus(
        protocolVersion: EmberProtocol.version, token: "current",
        buildIdentity: context.identity, processId: 11,
        loadedGenerations: [], expectedBuildUUIDs: ["uuid"], buildMatchesProcess: true))
    #expect(bridge.connectedProcess() == 11)
}

private func deviceContext(signingIdentity: String? = "SIGNING") -> BuildContext {
    BuildContext(moduleName: "App", swiftCompilerPath: "/swiftc", swiftCompilerVersion: "6",
                 targetTriple: "arm64-apple-ios16.0", sdkPath: "/sdk", sdkName: "iphoneos",
                 appBinaryPath: "/tmp/App.app/App", moduleSearchPaths: [],
                 extraCompilerFlags: [], sourceRoots: [], bundleIdentifier: "dev.example.App",
                 debugDylibPath: "/tmp/App.app/App.debug.dylib",
                 deviceIdentifier: "DEVICE-ID", codeSigningIdentity: signingIdentity)
}

@Test func physicalDeviceBridgeSignsTransfersAndReadsTheRuntimeReply() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("device-bridge-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let image = root.appendingPathComponent("Patch_001.dylib")
    try Data("image".utf8).write(to: image)

    let recorder = DeviceCommandRecorder()
    let bridge = PhysicalDeviceBridge(context: deviceContext(), workDirectory: root,
                                      runner: recorder.run)
    try bridge.writeSession(token: "token", buildIdentity: "identity", buildUUIDs: ["uuid"])
    let delivered = try bridge.deliver(image)
    let request = LoadPatchRequest(generation: 1, path: delivered.path,
                                   buildIdentity: "identity", buildUUIDs: ["uuid"],
                                   declarations: ["Cart.discountLabel()"])
    let reply = try await bridge.requestLoad(request)

    guard case .loaded(let generation, _, let registered, let refreshed) = reply.result else {
        Issue.record("expected a loaded response")
        return
    }
    #expect(generation == 1)
    #expect(registered == 1)
    #expect(refreshed == "layout")
    #expect(reply.processId == 42)
    #expect(recorder.requestToken == "token")

    let calls = recorder.calls
    #expect(calls.contains { $0.0 == "/usr/bin/codesign" && $0.1.first == "--force" })
    #expect(calls.contains { $0.1.contains("Documents/Patches") })
    #expect(calls.contains { $0.1.contains("Documents/SpliceRequests") })
    #expect(calls.contains { $0.1.contains(where: { $0.hasPrefix("Documents/SpliceResponses/") }) })
    #expect(calls.filter { $0.0 == "/usr/bin/xcrun" }.allSatisfy {
        $0.1.contains("DEVICE-ID") && $0.1.contains("dev.example.App")
    })
}

@Test func physicalDeviceRuntimeLogsAreQueuedOneWayTokenBoundRequests() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("device-log-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let recorder = DeviceCommandRecorder()
    let bridge = PhysicalDeviceBridge(context: deviceContext(), workDirectory: root,
                                      runner: recorder.run)
    try bridge.writeSession(token: "current", buildIdentity: "identity", buildUUIDs: ["uuid"])

    let log = RuntimeLogMessage(level: .error, message: "[COMPILE] Cart.swift\nfailed")
    recorder.delayRuntimeLogs(by: 0.2)
    let started = Date()
    bridge.sendRuntimeLog(log)
    #expect(Date().timeIntervalSince(started) < 0.1,
            "runtime log delivery blocked the patch coordinator")

    try await eventually { recorder.runtimeLog != nil }
    #expect(recorder.runtimeLog == log)
    #expect(recorder.runtimeLogToken == "current")
    #expect(!recorder.calls.contains { call in
        call.1.prefix(4) == ["devicectl", "device", "copy", "from"]
    })
}

@Test func physicalDeviceRuntimeLogsKeepOnlyTheNewestPendingResult() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("device-log-coalesce-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let recorder = DeviceCommandRecorder()
    let bridge = PhysicalDeviceBridge(context: deviceContext(), workDirectory: root,
                                      runner: recorder.run)
    try bridge.writeSession(token: "current", buildIdentity: "identity", buildUUIDs: ["uuid"])

    let first = RuntimeLogMessage(level: .success, message: "first result")
    let superseded = RuntimeLogMessage(level: .error, message: "superseded result")
    let latest = RuntimeLogMessage(level: .success, message: "latest result")
    // The first transfer is held once it starts, so the next two are queued
    // while it is known to be in progress. This used to be a 0.2 s delay,
    // which a busy CI runner could spend before the test sent them.
    recorder.holdRuntimeLogs()
    defer { recorder.releaseRuntimeLogs() }
    bridge.sendRuntimeLog(first)
    try await eventually { recorder.startedRuntimeLogTransfers > 0 }
    #expect(recorder.startedRuntimeLogTransfers == 1)

    bridge.sendRuntimeLog(superseded)
    bridge.sendRuntimeLog(latest)
    #expect(recorder.runtimeLogs.isEmpty, "the first transfer finished before it was released")
    recorder.releaseRuntimeLogs()

    try await eventually { recorder.runtimeLogs.last == latest }
    #expect(recorder.runtimeLogs == [first, latest])
    #expect(recorder.startedRuntimeLogTransfers == 2)
}

@Test func aSessionCopyFailureAdvisesReconnectingRatherThanRestarting() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("device-session-failure-\(UUID().uuidString)", isDirectory: true)
    let recorder = DeviceCommandRecorder()
    recorder.copyToFailures["Documents/splice-session.json"] =
        "ERROR: the device is not connected"
    let context = deviceContext()
    let bridge = PhysicalDeviceBridge(context: context, workDirectory: root,
                                      runner: recorder.run)
    do {
        try bridge.writeSession(token: "token", buildIdentity: context.identity,
                                buildUUIDs: ["uuid"])
        Issue.record("a failed session copy should throw")
    } catch let error as EmberError {
        #expect(error.stage == .transfer)
        #expect(error.subject == "splice-session.json")
        #expect(error.reason.contains("devicectl could not copy to the physical device"))
        #expect(error.reason.contains("the device is not connected"))
        #expect(error.recovery == .reconnect)
        #expect(!error.description.contains("restart the app"))
        #expect(error.description.contains("Action: reconnect the device and unlock it"))
        #expect(error.description.contains("A change that was not delivered is sent with the next edit"))
    }
}

@Test func aPatchCopyFailureAdvisesReconnectingRatherThanRestarting() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("device-patch-failure-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let image = root.appendingPathComponent("Patch_001.dylib")
    try Data("image".utf8).write(to: image)

    let recorder = DeviceCommandRecorder()
    recorder.copyToFailures["Documents/Patches"] = "ERROR: the device is locked"
    let bridge = PhysicalDeviceBridge(context: deviceContext(), workDirectory: root,
                                      runner: recorder.run)
    do {
        _ = try bridge.deliver(image)
        Issue.record("a failed patch copy should throw")
    } catch let error as EmberError {
        #expect(error.stage == .transfer)
        #expect(error.subject == "Patches")
        #expect(error.reason.contains("the device is locked"))
        #expect(error.recovery == .reconnect)
        #expect(!error.description.contains("restart the app"))
        #expect(error.description.contains("Action: reconnect the device and unlock it"))
    }
}

@Test func aRequestCopyFailureStillRequiresARestart() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("device-request-failure-\(UUID().uuidString)", isDirectory: true)
    let recorder = DeviceCommandRecorder()
    let context = deviceContext()
    let bridge = PhysicalDeviceBridge(context: context, workDirectory: root,
                                      runner: recorder.run)
    try bridge.writeSession(token: "token", buildIdentity: context.identity,
                            buildUUIDs: ["uuid"])
    recorder.copyToFailures["Documents/SpliceRequests"] =
        "ERROR: the device is not connected"
    let request = LoadPatchRequest(generation: 1, path: "Documents/Patches/Patch_001.dylib",
                                   buildIdentity: context.identity, buildUUIDs: ["uuid"],
                                   declarations: ["Cart.discountLabel()"])
    do {
        _ = try await bridge.requestLoad(request)
        Issue.record("a failed request copy should throw")
    } catch let error as EmberError {
        #expect(error.stage == .transfer)
        #expect(error.subject == "SpliceRequests")
        #expect(error.reason.contains("the device is not connected"))
        #expect(error.recovery == .restart)
        #expect(error.description.contains("Action: restart the app."))
    }
}

@Test func aPatchSignedByAnotherTeamIsNeverTransferred() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("device-team-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let image = root.appendingPathComponent("Patch_001.dylib")
    try Data("image".utf8).write(to: image)

    let recorder = DeviceCommandRecorder()
    recorder.patchTeam = "OTHER"
    let bridge = PhysicalDeviceBridge(context: deviceContext(), workDirectory: root,
                                      runner: recorder.run)
    do {
        _ = try bridge.deliver(image)
        Issue.record("a mismatched TeamIdentifier should be rejected")
    } catch let error as EmberError {
        #expect(error.stage == .link)
        #expect(error.reason.contains("OTHER"))
    }
    #expect(!recorder.calls.contains { $0.0 == "/usr/bin/xcrun" })
}

@Test func aMissingSigningIdentityFailsBeforeCodesign() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("device-signing-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let image = root.appendingPathComponent("Patch_001.dylib")
    try Data("image".utf8).write(to: image)

    let recorder = DeviceCommandRecorder()
    let bridge = PhysicalDeviceBridge(context: deviceContext(signingIdentity: nil),
                                      workDirectory: root, runner: recorder.run)
    #expect(throws: EmberError.self) { _ = try bridge.deliver(image) }
    #expect(recorder.calls.isEmpty)
}

private struct DeviceSave {
    let recorder = DeviceCommandRecorder()
    let context = deviceContext()
    let server: IPCServer
    let coordinator: PatchCoordinator
    let file: URL

    init(root: URL) async throws {
        server = try IPCServer()
        file = root.appendingPathComponent("Value.swift")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "func value() -> Int { 1 }".write(to: file, atomically: true, encoding: .utf8)
        var build = context
        build.swiftCompilerPath = "/usr/bin/true"
        build.sourceRoots = [root.path]
        let bridge = PhysicalDeviceBridge(context: build, workDirectory: root, runner: recorder.run)
        coordinator = PatchCoordinator(
            context: build, server: server, workDirectory: root, deliver: { $0 },
            inventory: ModuleInventory(keys: ["App": 1]), buildUUIDs: [], sourceResolver: nil,
            physicalDevice: bridge)
        try await coordinator.primeBaselines(from: [root])
        try await coordinator.announceSession()
    }

    func connect(_ pid: Int32) throws {
        recorder.status = try JSONEncoder().encode(TestDeviceStatus(
            protocolVersion: EmberProtocol.version, token: server.token,
            buildIdentity: context.identity, processId: pid,
            loadedGenerations: [], expectedBuildUUIDs: [], buildMatchesProcess: true))
    }

    func save(_ value: Int) async throws -> PatchCoordinator.Outcome {
        try "func value() -> Int { \(value) }".write(to: file, atomically: true, encoding: .utf8)
        return await coordinator.handle(change: file)
    }
}

@Test func deviceLoadByTheRelaunchedProcessRequiresAnotherRestart() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let h = try await DeviceSave(root: root)
    try h.connect(41)
    guard case .rejected(let error) = try await h.save(2) else {
        Issue.record("the replacement process loaded its predecessor's patch")
        return
    }
    #expect(error.recovery == .restart)
    try h.connect(42)
    #expect(try await h.coordinator.maintainPhysicalSession())
    guard case .sessionUncertain = try await h.save(1) else {
        Issue.record("reverting hid a patch loaded by the replacement process")
        return
    }
    try h.connect(43)
    h.recorder.replyProcess = 43
    guard case .applied = try await h.save(2) else {
        Issue.record("the next process could not apply the edit")
        return
    }
}

@Test func deviceSaveWithoutAProcessWaitsForConnection() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let h = try await DeviceSave(root: root)
    h.recorder.loseReply = true
    guard case .rejected(let error) = try await h.save(2) else {
        Issue.record("expected a connection failure")
        return
    }
    #expect(error.recovery == .reconnect)
    #expect(h.recorder.calls.allSatisfy { !$0.1.contains("Documents/SpliceRequests") })
    #expect(await h.coordinator.isUncertain == false)

    try h.connect(42)
    guard case .rejected(let lost) = try await h.save(2) else {
        Issue.record("expected a lost load reply")
        return
    }
    #expect(lost.recovery == .restart)
    #expect(try await h.coordinator.maintainPhysicalSession())
    #expect(await h.coordinator.isUncertain)
    h.recorder.loseReply = false
    try h.connect(43)
    h.recorder.replyProcess = 43
    #expect(try await h.coordinator.maintainPhysicalSession())
    guard case .applied = try await h.save(2) else {
        Issue.record("the retry after relaunch did not apply")
        return
    }
}

@Test(arguments: [LoadPatchResult.failed(stage: .load, message: "failed"),
                  .rejected(reason: "rejected")])
func aDeviceRefusalFromANewProcessRestoresTheBuild(result: LoadPatchResult) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let h = try await DeviceSave(root: root)
    try h.connect(42)
    guard case .applied = try await h.save(2) else {
        Issue.record("the first patch did not apply")
        return
    }
    h.recorder.replyProcess = 43
    h.recorder.loadResult = result
    guard case .rejected = try await h.save(3) else {
        Issue.record("expected a refusal")
        return
    }
    #expect(await h.coordinator.takeProcessRestart()?.processId == 43)
    guard case .unchanged = try await h.save(1) else {
        Issue.record("the refusal left the previous process's baseline in place")
        return
    }
}

@Test(arguments: [true, false])
func heartbeatFindsTheNewProcessDuringLoad(oldProcessReplies: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let h = try await DeviceSave(root: root)
    try h.connect(41)
    h.recorder.replyProcess = oldProcessReplies ? 41 : 42
    h.recorder.holdReply(true)
    async let save = h.save(2)
    defer { h.recorder.holdReply(false) }
    // The save prepares its patch first; 8 s was not enough on a busy CI runner.
    try await eventually(timeout: .seconds(120)) {
        h.recorder.polledForReply
    }
    try #require(h.recorder.polledForReply)
    try h.connect(42)
    try #require(try await h.coordinator.maintainPhysicalSession())
    // Runtime log deduplication is per process and uses the cached connection.
    let log = RuntimeLogMessage(level: .info, message: "connected")
    #expect(await h.coordinator.reportToRuntime(log))
    h.recorder.holdReply(false)
    guard case .rejected(let error) = try await save else {
        Issue.record("committed a patch across a relaunch")
        return
    }
    #expect(await h.coordinator.reportToRuntime(log) == false, "the reply replaced the heartbeat's process")
    if oldProcessReplies {
        #expect(error.recovery == .editAndRetry)
        #expect(await h.coordinator.isUncertain == false)
        h.recorder.replyProcess = 42
        guard case .applied = try await h.save(2) else {
            Issue.record("the replacement process missed the pending save")
            return
        }
    } else {
        #expect(error.recovery == .restart)
        #expect(await h.coordinator.isUncertain)
        #expect(try await h.coordinator.maintainPhysicalSession())
        #expect(await h.coordinator.isUncertain)
    }
}

@Test func transientDeviceStatusFailureDefersTheSameSave() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let h = try await DeviceSave(root: root)
    try h.connect(42)
    guard case .applied = try await h.save(2) else {
        Issue.record("the initial save failed")
        return
    }
    let before = h.recorder.calls.count
    h.recorder.status = nil
    guard case .rejected(let error) = try await h.save(3) else {
        Issue.record("the save used a stale connection")
        return
    }
    #expect(error.recovery == .reconnect)
    #expect(await h.coordinator.hasPhysicalProcess == false)
    let calls = h.recorder.calls.dropFirst(before)
    #expect(calls.allSatisfy { !$0.1.contains("Documents/SpliceRequests") })
    try h.connect(42)
    h.recorder.loadResult = .loaded(generation: 2, durationMs: 2, registered: 1, refreshed: "layout")
    guard case .applied = try await h.save(3) else {
        Issue.record("saving the same text after reconnection did not apply the patch")
        return
    }
}
