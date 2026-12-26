import Foundation
import Testing
import EmberCore
@testable import EmberCLI
@testable import EmberDaemon

private func withWatcher(
    _ operation: (URL, FileWatcher) throws -> Void
) throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("swift-ember-file-watcher-\(UUID().uuidString)",
                                isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try operation(root, FileWatcher(roots: [root]))
}

private func write(_ source: String, to url: URL) throws {
    try Data(source.utf8).write(to: url, options: .atomic)
}

@Test func primingDoesNotReportExistingSources() throws {
    try withWatcher { root, watcher in
        try write("struct Existing {}", to: root.appendingPathComponent("Existing.swift"))
        try watcher.prime()
        #expect(try watcher.poll().isEmpty)
    }
}

@Test func addingAndModifyingASourceAreDistinguished() throws {
    try withWatcher { root, watcher in
        try watcher.prime()
        let source = root.appendingPathComponent("Feature.swift")

        try write("struct Feature {}", to: source)
        #expect(try watcher.poll() == [.init(url: source, kind: .added)])

        // Pick a deterministic value instead of depending on the filesystem's
        // timestamp resolution when the two writes happen in the same test.
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: source.path)
        #expect(try watcher.poll() == [.init(url: source, kind: .modified)])
    }
}

@Test func anAtomicSaveOfIdenticalTextIsReported() throws {
    try withWatcher { root, watcher in
        let source = root.appendingPathComponent("Feature.swift")
        try write("struct Feature {}", to: source)
        try watcher.prime()
        try write("struct Feature {}", to: source)
        #expect(try watcher.poll() == [.init(url: source, kind: .modified)])
    }
}

@Test func removingASourceIsReported() throws {
    try withWatcher { root, watcher in
        let source = root.appendingPathComponent("Removed.swift")
        try write("struct Removed {}", to: source)
        try watcher.prime()

        try FileManager.default.removeItem(at: source)
        #expect(try watcher.poll() == [.init(url: source, kind: .removed)])
    }
}

@Test func renamingASourceReportsBothHalvesInOnePoll() throws {
    try withWatcher { root, watcher in
        let old = root.appendingPathComponent("Old.swift")
        let new = root.appendingPathComponent("New.swift")
        try write("struct Feature {}", to: old)
        try watcher.prime()

        try FileManager.default.moveItem(at: old, to: new)
        #expect(try watcher.poll() == [
            .init(url: new, kind: .added),
            .init(url: old, kind: .removed),
        ])
    }
}

@Test func anAtomicSaveRemainsAModification() throws {
    try withWatcher { root, watcher in
        let source = root.appendingPathComponent("Atomic.swift")
        try write("struct Atomic { let value = 1 }", to: source)
        try watcher.prime()

        try write("struct Atomic { let value = 2 }", to: source)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: source.path)
        #expect(try watcher.poll() == [.init(url: source, kind: .modified)])
    }
}

@Test func nonSwiftFilesAreIgnored() throws {
    try withWatcher { root, watcher in
        try watcher.prime()
        try write("notes", to: root.appendingPathComponent("Notes.txt"))
        #expect(try watcher.poll().isEmpty)
    }
}

@Test func excludedFilesAndDirectoriesDoNotProduceChanges() throws {
    try withWatcher { root, _ in
        let generated = root.appendingPathComponent("Generated", isDirectory: true)
        let ignoredFile = root.appendingPathComponent("Ignored.swift")
        let includedFile = root.appendingPathComponent("Included.swift")
        try FileManager.default.createDirectory(at: generated, withIntermediateDirectories: true)
        try write("struct Generated {}", to: generated.appendingPathComponent("Generated.swift"))
        try write("struct Ignored {}", to: ignoredFile)
        try write("struct Included {}", to: includedFile)

        let watcher = FileWatcher(roots: [root], excluding: [generated], excludingFiles: [ignoredFile])
        try watcher.prime()

        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: 60)],
            ofItemAtPath: generated.appendingPathComponent("Generated.swift").path)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: ignoredFile.path)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: includedFile.path)

        #expect(try watcher.poll() == [.init(url: includedFile, kind: .modified)])
    }
}

@Test func exclusionsRespectPathComponentBoundaries() {
    let filter = SourcePathFilter(
        excluding: [URL(fileURLWithPath: "/project/Sources")],
        excludingFiles: [URL(fileURLWithPath: "/project/Tests/Ignore.swift")])

    #expect(filter.excludes(URL(fileURLWithPath: "/project/Sources/Feature.swift")))
    #expect(filter.excludes(URL(fileURLWithPath: "/project/Sources")))
    #expect(!filter.excludes(URL(fileURLWithPath: "/project/SourcesExtra/Feature.swift")))
    #expect(filter.excludes(URL(fileURLWithPath: "/project/Tests/./Ignore.swift")))
    #expect(!filter.excludes(URL(fileURLWithPath: "/project/Tests/Ignore.swift/Child.swift")))
    #expect(!filter.excludes(URL(fileURLWithPath: "/project/Tests/Ignore.swift.backup")))
}

@Test func thousandsOfExactFileExclusionsLeaveOtherSourcesVisible() {
    let root = URL(fileURLWithPath: "/project/Shared", isDirectory: true)
    let files = (0..<4_096).map { root.appendingPathComponent("Test\($0).swift") }
    let filter = SourcePathFilter(excludingFiles: files)

    #expect(files.allSatisfy { filter.excludes($0) })
    #expect(!filter.excludes(root))
    #expect(!filter.excludes(root.appendingPathComponent("Test4096.swift")))
    #expect(!filter.excludes(root.appendingPathComponent("Feature.swift")))
}

@Test func anIncompleteScanPreservesTheLastCompleteSnapshot() throws {
    try withWatcher { root, watcher in
        let source = root.appendingPathComponent("Feature.swift")
        let unavailable = root.deletingLastPathComponent()
            .appendingPathComponent("\(root.lastPathComponent)-unavailable", isDirectory: true)
        try write("struct Feature { let value = 1 }", to: source)
        try watcher.prime()

        try FileManager.default.moveItem(at: root, to: unavailable)
        defer {
            if FileManager.default.fileExists(atPath: unavailable.path),
               !FileManager.default.fileExists(atPath: root.path) {
                try? FileManager.default.moveItem(at: unavailable, to: root)
            }
            try? FileManager.default.removeItem(at: unavailable)
        }
        #expect(throws: FileWatcher.ScanFailure.self) {
            try watcher.poll()
        }

        try FileManager.default.moveItem(at: unavailable, to: root)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: source.path)
        #expect(try watcher.poll() == [.init(url: source, kind: .modified)])
    }
}

@Test func aRemovalRejectsTheWholeBatch() throws {
    try withWatcher { root, _ in
        let old = root.appendingPathComponent("Old.swift")
        let new = root.appendingPathComponent("New.swift")
        var guardState = Watch.RemovalGuard()
        let checked = guardState.check([
            .init(url: new, kind: .added),
            .init(url: old, kind: .removed),
        ])
        let error = try #require(checked)
        #expect(error.stage == .classify)
        #expect(error.reason.contains("Old.swift"))
        #expect(error.reason.contains("this batch cannot be applied safely"))
        #expect(error.reason.contains("restart the watcher"))
        #expect(error.reason.contains("`xcode start` Build post-action"))
        #expect(error.recovery == .rebuild)
    }
}

@Test func anOrdinaryModificationDoesNotRejectTheBatch() {
    var guardState = Watch.RemovalGuard()
    let change = FileWatcher.Change(
        url: URL(fileURLWithPath: "/project/Sources/Feature.swift"), kind: .modified)
    let checked = guardState.check([change])
    #expect(checked == nil)
}

@Test func aRenameKeepsRejectingChangesUntilTheWatcherRestarts() throws {
    try withWatcher { root, _ in
        let old = root.appendingPathComponent("Old.swift")
        let new = root.appendingPathComponent("New.swift")
        let unrelated = root.appendingPathComponent("Unrelated.swift")
        var guardState = Watch.RemovalGuard()

        let initial = guardState.check([
            .init(url: new, kind: .added),
            .init(url: old, kind: .removed),
        ])
        #expect(initial != nil)

        // Even an exact restoration cannot replay another file changed in a
        // rejected batch. A rebuild starts a fresh watcher and baseline.
        try write("struct Restored {}", to: old)
        let restored = guardState.check([
            .init(url: old, kind: .added),
        ])
        #expect(restored != nil)

        let checked = guardState.check([
            .init(url: unrelated, kind: .modified),
        ])
        let later = try #require(checked)
        #expect(later.reason.contains("Old.swift"))
    }
}

// MARK: - FSEvents wake-ups

private final class ChangeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var batches: [[FileWatcher.Change]] = []
    func append(_ batch: [FileWatcher.Change]) { lock.withLock { batches.append(batch) } }
    var all: [[FileWatcher.Change]] { lock.withLock { batches } }
}

private func waitUntil(timeout: Duration, _ condition: () -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while clock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

private func temporaryRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("swift-ember-fsevents-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

@Test func aFileSystemEventReportsASaveLongBeforeThePollingInterval() async throws {
    let root = try temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("Feature.swift")
    try write("struct Feature { let value = 1 }", to: source)

    // An interval no test run will reach: only an event can explain a report.
    let watcher = FileWatcher(roots: [root], interval: .seconds(600), backstopInterval: .seconds(600))
    try watcher.prime()
    let log = ChangeLog()
    watcher.start { log.append($0) }
    defer { watcher.stop() }
    #expect(watcher.isUsingFileSystemEvents)

    // FSEvents may deliver the stream's own start-up after a short delay; let
    // it settle so the measurement below is of the save.
    try await Task.sleep(for: .milliseconds(200))
    let clock = ContinuousClock()
    let saved = clock.now
    try write("struct Feature { let value = 2 }", to: source)
    // What this proves is that an event, not the interval, woke the loop --
    // so the bound is a tenth of the interval, not a latency target. The
    // latency (a 33 ms median) is measured on a quiet machine and kept in
    // PRD.md. Under a parallel test run FSEvents itself is late: fseventsd
    // delivered this save 8 s after it on a CI runner busy with compilers.
    let reported = await waitUntil(timeout: .seconds(60)) {
        log.all.flatMap { $0 }.contains(.init(url: source.standardizedFileURL, kind: .modified))
    }
    #expect(reported, "no change reported within 60 s; FSEvents did not wake the poll")
    #expect(clock.now - saved < .seconds(60))
}

@Test func withoutFileSystemEventsTheIntervalStillDrivesDetection() async throws {
    let root = try temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("Feature.swift")

    let watcher = FileWatcher(roots: [root], interval: .milliseconds(20), fileSystemEvents: false)
    try watcher.prime()
    let log = ChangeLog()
    watcher.start { log.append($0) }
    defer { watcher.stop() }
    #expect(!watcher.isUsingFileSystemEvents)

    try write("struct Feature {}", to: source)
    let reported = await waitUntil(timeout: .seconds(5)) {
        log.all.flatMap { $0 }.contains(.init(url: source.standardizedFileURL, kind: .added))
    }
    #expect(reported)
}

@Test func stoppingDoesNotWaitForTheInterval() async throws {
    let root = try temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let watcher = FileWatcher(roots: [root], interval: .seconds(60))
    try watcher.prime()
    let log = ChangeLog()
    watcher.start { log.append($0) }
    watcher.stop()
    #expect(!watcher.isUsingFileSystemEvents)

    // A save after stop must not be reported, by an event or otherwise.
    try write("struct Late {}", to: root.appendingPathComponent("Late.swift"))
    try await Task.sleep(for: .milliseconds(300))
    #expect(log.all.isEmpty)
}

@Test func eventsUnderHiddenOrExcludedDirectoriesDoNotWakeTheLoop() {
    let roots = [(real: "/private/var/project/Sources", original: "/var/project/Sources")]
    let filter = SourcePathFilter(
        excluding: [URL(fileURLWithPath: "/var/project/Sources/Generated")])

    #expect(SourceEvents.isRelevant("/private/var/project/Sources/Feature/", roots: roots, sourceFilter: filter))
    #expect(SourceEvents.isRelevant("/var/project/Sources", roots: roots, sourceFilter: filter))
    #expect(!SourceEvents.isRelevant("/private/var/project/Sources/.build/x/", roots: roots, sourceFilter: filter))
    #expect(!SourceEvents.isRelevant("/private/var/project/Sources/Generated/A/", roots: roots, sourceFilter: filter))
    #expect(SourceEvents.isRelevant("/private/var/project/Sources/GeneratedExtra/", roots: roots, sourceFilter: filter))
    // Unknown is a wake: the scan, not this filter, decides what changed.
    #expect(SourceEvents.isRelevant("/elsewhere/File.swift", roots: roots, sourceFilter: filter))
}

@Test func aSignalBeforeTheWaitIsNotLost() async {
    let wakeup = PollWakeup()
    wakeup.signal()
    let clock = ContinuousClock()
    let start = clock.now
    await wakeup.wait(for: .seconds(600))
    // Far short of the 600 s wait: the earlier signal ended it.
    #expect(clock.now - start < .seconds(60))
    // Consumed: the next wait runs to its interval.
    let second = clock.now
    await wakeup.wait(for: .milliseconds(50))
    #expect(clock.now - second >= .milliseconds(40))
}

@Test func theBackstopIsSlowOnlyWhileFileSystemEventsRun() throws {
    let root = try temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }

    let withEvents = FileWatcher(roots: [root])
    try withEvents.prime()
    withEvents.start { _ in }
    defer { withEvents.stop() }
    #expect(withEvents.isUsingFileSystemEvents)
    #expect(withEvents.pollingInterval == .seconds(2))

    let withoutEvents = FileWatcher(roots: [root], fileSystemEvents: false)
    try withoutEvents.prime()
    withoutEvents.start { _ in }
    defer { withoutEvents.stop() }
    #expect(withoutEvents.pollingInterval == .milliseconds(150))

    // A backstop never polls more often than the caller asked.
    let slow = FileWatcher(roots: [root], interval: .seconds(60))
    try slow.prime()
    slow.start { _ in }
    defer { slow.stop() }
    #expect(slow.pollingInterval == .seconds(60))
}

@Test func aSaveBetweenPrimingAndStartingIsReportedWithoutWaitingForTheBackstop() async throws {
    let root = try temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("Early.swift")

    // Events off, so only the first scan can see it: FSEvents sometimes
    // still delivers a write made just before the stream started, which made
    // this pass without the scan it is about.
    let watcher = FileWatcher(roots: [root], interval: .seconds(60), fileSystemEvents: false)
    try watcher.prime()
    try write("struct Early {}", to: source)
    let log = ChangeLog()
    watcher.start { log.append($0) }
    defer { watcher.stop() }

    let reported = await waitUntil(timeout: .seconds(2)) {
        log.all.flatMap { $0 }.contains(.init(url: source.standardizedFileURL, kind: .added))
    }
    #expect(reported, "the save before start waited for the 60 s interval")
}
