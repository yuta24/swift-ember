import Darwin
import Foundation
import Testing
import EmberCore
@testable import EmberCLI

private final class Captured: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ line: Data) { lock.withLock { data.append(line) } }
    func document() throws -> [String: Any] {
        try #require(lock.withLock {
            try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        })
    }
}

private final class EventFile: @unchecked Sendable {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("ember-events-\(UUID()).ndjson")

    init() { FileManager.default.createFile(atPath: url.path, contents: nil) }
    deinit { try? FileManager.default.removeItem(at: url) }

    func append(_ text: String) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    func event(_ seq: Int, _ type: String, _ extra: String = "", watcher: Int32? = 100) throws {
        let pid = watcher.map { #","watcher":\#($0)"# } ?? ""
        try append(#"{"v":1,"seq":\#(seq),"type":"\#(type)"\#(pid)\#(extra)}"# + "\n")
    }

    /// What `start` does for a new watcher: a new file at the same path.
    func replace() throws {
        try FileManager.default.removeItem(at: url)
        FileManager.default.createFile(atPath: url.path, contents: nil)
    }
}

private func wait(
    _ file: EventFile, after cursor: EventCursor?, pid: Int32 = 100, timeout: TimeInterval = 5,
    probe: (() -> Wait.Probe)? = nil
) throws -> (Int32, [String: Any]) {
    let output = Captured()
    let code = Wait.run(after: cursor, timeout: timeout, poll: 0.01, output: output.append,
                        probe: probe ?? { Wait.Probe(watcher: Wait.Watcher(pid: pid, events: file.url),
                                                     changing: false) })
    return (code, try output.document())
}

@Test func cursorsRoundTripAndRejectMalformedText() {
    #expect(EventCursor("42:7") == EventCursor(pid: 42, seq: 7))
    #expect(EventCursor(pid: 42, seq: 7).description == "42:7")
    for text in ["", "42", "42:", ":7", "0:1", "-1:2", "a:b", "1:2:3"] {
        #expect(EventCursor(text) == nil, "\(text)")
    }
}

@Test func waitSkipsWhatTheCursorAlreadySawAndReturnsTheFirstOutcome() throws {
    let file = EventFile()
    try file.event(1, "started")
    try file.event(2, "reloaded", #","generation":1"#)
    try file.event(3, "warning", #","message":"later""#)
    try file.event(4, "reloaded", #","generation":2"#)
    try file.event(5, "error")
    let (code, doc) = try wait(file, after: EventCursor(pid: 100, seq: 2))
    #expect(code == 0)
    #expect(doc["v"] as? Int == 1)
    #expect(doc["type"] as? String == "wait")
    #expect(doc["outcome"] as? String == "reloaded")
    #expect(doc["cursor"] as? String == "100:4")
    #expect((doc["event"] as? [String: Any])?["generation"] as? Int == 2)
    #expect((doc["events"] as? [[String: Any]])?.compactMap { $0["type"] as? String } == ["warning"])
}

@Test(arguments: [
    ("rebuild_required", "", "rebuild_required", Int32(2)),
    ("rebuild_failed", "", "rebuild_failed", 2),
    ("error", "", "error", 3),
    ("session_uncertain", "", "session_uncertain", 3),
    ("rebuild_completed", "", "rebuilt", 0),
    ("unchanged", "", "unchanged", 0),
])
func eachOutcomeHasItsOwnExitCode(type: String, extra: String, outcome: String, code expected: Int32) throws {
    let file = EventFile()
    try file.event(1, type, extra)
    let (code, doc) = try wait(file, after: EventCursor(pid: 100, seq: 0))
    #expect(code == expected)
    #expect(doc["outcome"] as? String == outcome)
}

/// A relaunch is said between saves; it is not the outcome of one, so `wait`
/// keeps waiting and hands it back with the events that came before.
@Test func aRelaunchNoticeIsNotTheOutcomeOfASave() throws {
    let file = EventFile()
    try file.event(1, "process_restarted", #","processId":7,"previousProcessId":6,"paths":["/A.swift"]"#)
    try file.event(2, "reloaded", #","generation":3"#)
    let (code, doc) = try wait(file, after: EventCursor(pid: 100, seq: 0))
    #expect(code == 0)
    #expect(doc["outcome"] as? String == "reloaded")
    #expect((doc["events"] as? [[String: Any]])?.compactMap { $0["type"] as? String } == ["process_restarted"])
}

@Test func aRejectionTheWatcherIsRebuildingForWaitsForTheRebuild() throws {
    let file = EventFile()
    try file.event(1, "rebuild_required", #","rebuilding":true"#)
    try file.event(2, "rebuild_started")
    try file.event(3, "rebuild_completed", #","processId":7"#)
    let (code, doc) = try wait(file, after: EventCursor(pid: 100, seq: 0))
    #expect(code == 0)
    #expect(doc["outcome"] as? String == "rebuilt")
    #expect((doc["events"] as? [[String: Any]])?.compactMap { $0["type"] as? String }
            == ["rebuild_required", "rebuild_started"])
}

@Test func aTimeoutKeepsTheCursorAtTheLastEventRead() throws {
    let file = EventFile()
    try file.event(1, "started")
    try file.event(2, "connected")
    // Written but not finished: not an event yet.
    try file.append(#"{"v":1,"seq":3,"type":"reloaded""#)
    let (code, doc) = try wait(file, after: EventCursor(pid: 100, seq: 1), timeout: 0.1)
    #expect(code == 4)
    #expect(doc["outcome"] as? String == "timed_out")
    #expect(doc["cursor"] as? String == "100:2")
    #expect(doc["event"] == nil)
}

@Test func noCursorMeansFromNowAndALaterLineIsSeen() throws {
    let file = EventFile()
    try file.event(1, "reloaded")
    let writer = concurrently {
        Thread.sleep(forTimeInterval: 0.1)
        try file.event(2, "error")
    }
    let (code, doc) = try wait(file, after: nil)
    try writer()
    #expect(code == 3)
    #expect(doc["cursor"] as? String == "100:2")
}

@Test func aCursorFromAnEarlierWatcherReadsTheNewOneFromItsStart() throws {
    let file = EventFile()
    try file.event(1, "reloaded", #","generation":9"#, watcher: 100)
    let (code, doc) = try wait(file, after: EventCursor(pid: 99, seq: 50))
    #expect(code == 0)
    #expect(doc["cursor"] as? String == "100:1")
}

/// `xcode start` after a build: the old watcher says `stopped`, the record
/// goes away while the session lock is held, and a new watcher starts with a
/// new file whose events count from 1 again.
@Test func aRestartDuringTheWaitIsFollowedToTheNewWatcher() throws {
    let file = EventFile()
    try file.event(1, "started")
    try file.event(2, "connected")
    let state = Box(Wait.Probe(watcher: Wait.Watcher(pid: 100, events: file.url), changing: false))
    let restart = concurrently {
        Thread.sleep(forTimeInterval: 0.1)
        try file.event(3, "stopped")
        Thread.sleep(forTimeInterval: 0.05)
        state.set(Wait.Probe(watcher: nil, changing: true))
        try file.replace()
        // Written before the new record exists, and numbered from 1.
        try file.event(1, "started", watcher: 101)
        Thread.sleep(forTimeInterval: 0.1)
        state.set(Wait.Probe(watcher: Wait.Watcher(pid: 101, events: file.url), changing: false))
        try file.event(2, "connected", watcher: 101)
        try file.event(3, "reloaded", #","generation":1"#, watcher: 101)
    }
    let (code, doc) = try wait(file, after: EventCursor(pid: 100, seq: 2)) { state.get() }
    try restart()
    #expect(code == 0)
    #expect(doc["outcome"] as? String == "reloaded")
    #expect(doc["cursor"] as? String == "101:3")
    #expect((doc["events"] as? [[String: Any]])?.compactMap { $0["type"] as? String }
            == ["stopped", "started", "connected"])
}

@Test func aStoppedWatcherThatNothingReplacesIsNotRunning() throws {
    let file = EventFile()
    try file.event(1, "stopped")
    let (code, doc) = try wait(file, after: EventCursor(pid: 100, seq: 0)) {
        Wait.Probe(watcher: nil, changing: false)
    }
    #expect(code == 5)
    #expect(doc["outcome"] as? String == "not_running")
}

@Test func aFailedSourceScanIsNotTheSavesOutcome() throws {
    let file = EventFile()
    try file.event(1, "error", #","stage":"watch","recovery":"retry""#)
    try file.event(2, "reloaded")
    let (code, doc) = try wait(file, after: EventCursor(pid: 100, seq: 0))
    #expect(code == 0)
    #expect((doc["events"] as? [[String: Any]])?.first?["stage"] as? String == "watch")
}

@Test func aWatcherWithoutAnEventFileSaysWhy() throws {
    let file = EventFile()
    try FileManager.default.removeItem(at: file.url)
    let (code, doc) = try wait(file, after: EventCursor(pid: 100, seq: 0))
    #expect(code == 5)
    #expect((doc["reason"] as? String)?.contains("no event file") == true)
    #expect(EventLogReader.cursor(pid: 100, events: file.url) == nil)
}

@Test func aFailedEventWriteDoesNotSpoilTheNextEvent() throws {
    let file = EventFile()
    // A line cut short by a failed write, as the event file's recovery
    // newline then ends it.
    try file.append(#"{"v":1,"seq":1,"type":"reloa"# + "\n")
    try file.event(2, "reloaded")
    var reader = EventLogReader(url: file.url)
    #expect(reader.next().map(\.seq) == [2])
}

@Test func noWatcherIsNotRunning() throws {
    let file = EventFile()
    let (code, doc) = try wait(file, after: EventCursor(pid: 100, seq: 3)) {
        Wait.Probe(watcher: nil, changing: false)
    }
    #expect(code == 5)
    #expect(doc["outcome"] as? String == "not_running")
    #expect(doc["cursor"] as? String == "100:3")
}

@Test func theEventFileGetsEveryEventWhileStdoutStaysHuman() throws {
    let lines = Captured()
    let file = EventFile()
    let output = WatchOutput(json: false, eventLog: WatchOutput.eventLog(appendingTo: file.url),
                             writeLine: lines.append)
    var human: [String] = []
    output.report(.connected(processId: 1, bundleIdentifier: "App")) { human.append("connected") }
    output.report(.rejection(.init(stage: .classify, subject: "A.swift", reason: "r", recovery: .rebuild),
                             rebuilding: true)) { human.append("rejected") }
    output.report(.rejection(.init(stage: .classify, subject: "A.swift", reason: "r", recovery: .rebuild))) {}
    output.finish()
    #expect(human == ["connected", "rejected"])
    var reader = EventLogReader(url: file.url)
    let events = reader.next()
    #expect(events.map(\.type) == ["connected", "rebuild_required", "rebuild_required", "stopped"])
    #expect(events.map(\.seq) == [1, 2, 3, 4])
    #expect(events[1].object["rebuilding"] as? Bool == true)
    #expect(events.allSatisfy { $0.watcher == getpid() })
    #expect(events[2].object["rebuilding"] == nil)
}

/// Runs `work` on its own thread while the test blocks in `Wait.run`. Not a
/// Task: `Wait.run` sleeps synchronously on a cooperative-pool thread, and on
/// a three-core runner with other suites running the Task never got one.
/// Returns a join that rethrows what `work` threw.
private func concurrently(_ work: @escaping @Sendable () throws -> Void) -> () throws -> Void {
    let done = DispatchSemaphore(value: 0)
    let failure = Box<String?>(nil)
    Thread {
        do { try work() } catch { failure.set(String(describing: error)) }
        done.signal()
    }.start()
    return {
        done.wait()
        if let message = failure.get() { throw CocoaError(.fileWriteUnknown, userInfo: ["reason": message]) }
    }
}

private final class Box<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.withLock { value } }
    func set(_ new: Value) { lock.withLock { value = new } }
}

@Test func doctorJSONStillAnswersWhenThereIsNoBuildContext() throws {
    let output = Captured()
    Doctor.reportUnresolved("xcodebuild failed", output: output.append)
    let doc = try output.document()
    #expect(doc["type"] as? String == "doctor")
    #expect(doc["ready"] as? Bool == false)
    let check = try #require((doc["checks"] as? [[String: Any]])?.first)
    #expect(check["name"] as? String == "Build context")
    #expect(check["status"] as? String == "fail")
    #expect(check["detail"] as? String == "xcodebuild failed")
}

/// Taking a failed edit back to the running app's content is a result: the
/// event carries the files, `wait` ends on it, and exit 0 says the app
/// already matches the sources.
@Test func anUnchangedEventEndsTheWaitWithExitZeroAndItsFiles() throws {
    let file = EventFile()
    // The failure that was reported first: a deciding `error` a previous
    // `wait` already consumed, leaving its cursor behind.
    try file.event(1, "error", #","stage":"compile","recovery":"editAndRetry""#)
    try file.event(2, "unchanged", #","paths":["/tmp/A.swift","/tmp/B.swift"]"#)
    let (code, doc) = try wait(file, after: EventCursor(pid: 100, seq: 1))
    #expect(code == 0)
    #expect(doc["outcome"] as? String == "unchanged")
    #expect((doc["event"] as? [String: Any])?["paths"] as? [String]
            == ["/tmp/A.swift", "/tmp/B.swift"])
    #expect((doc["events"] as? [[String: Any]])?.isEmpty == true)
    #expect(doc["cursor"] as? String == "100:2")
}

/// The watcher writes the event like any other -- same shape as
/// `process_restarted`'s file list -- and says one short line in the text
/// display.
@Test func anUnchangedEventReachesEveryChannelWithOneHumanLine() throws {
    let lines = Captured()
    let file = EventFile()
    let output = WatchOutput(json: false, eventLog: WatchOutput.eventLog(appendingTo: file.url),
                             writeLine: lines.append)
    let paths = ["/tmp/Checkout.swift", "/tmp/Cart.swift"]
    var human: [String] = []
    output.report(.unchanged(paths: paths)) {
        human.append(Watch.unchangedMessage(paths.map { URL(fileURLWithPath: $0) }))
    }
    output.finish()
    #expect(human == ["unchanged  Checkout.swift, Cart.swift; the app is already running this content"])
    var reader = EventLogReader(url: file.url)
    let events = reader.next()
    #expect(events.map(\.type) == ["unchanged", "stopped"])
    #expect(events.map(\.seq) == [1, 2])
    #expect(events.first?.object["paths"] as? [String] == paths)
}
