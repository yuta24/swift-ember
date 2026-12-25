import Darwin
import Foundation

/// The background watcher's NDJSON events, the same lines `watch --json`
/// writes, kept in a file beside its text log so a caller that did not start
/// the watcher in its own terminal -- a coding agent, most of all -- can read
/// results without parsing prose.
///
/// A position in it is a cursor, `<watcher pid>:<seq>`. The pid is there
/// because a restarted watcher truncates the file and counts from 1 again: a
/// cursor from an earlier watcher means "everything this one has said".
public struct EventCursor: Equatable, CustomStringConvertible, Sendable {
    public let pid: Int32
    public let seq: UInt64

    public init(pid: Int32, seq: UInt64) {
        self.pid = pid
        self.seq = seq
    }

    public init?(_ text: String) {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let pid = Int32(parts[0]), pid > 0, let seq = UInt64(parts[1]) else {
            return nil
        }
        self.init(pid: pid, seq: seq)
    }

    public var description: String { "\(pid):\(seq)" }
}

struct EventLogReader {
    struct Event {
        let seq: UInt64
        let type: String
        /// The watcher that wrote it. Absent from events read off stdout, and
        /// from files written before it was recorded.
        let watcher: Int32?
        let object: [String: Any]
    }

    let url: URL
    private var offset: UInt64 = 0
    private var file: ino_t?

    init(url: URL) {
        self.url = url
    }

    /// Complete lines written since the last call. A line still being written
    /// is left for the next one. `start` replaces the file rather than
    /// truncating it, so a new watcher's file is recognised by its inode and
    /// read from the start, never from the old file's offset.
    mutating func next() -> [Event] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        var status = stat()
        guard fstat(handle.fileDescriptor, &status) == 0 else { return [] }
        if file != status.st_ino || UInt64(status.st_size) < offset {
            file = status.st_ino
            offset = 0
        }
        guard UInt64(status.st_size) > offset else { return [] }
        try? handle.seek(toOffset: offset)
        guard let data = try? handle.readToEnd(),
              let end = data.lastIndex(of: 0x0a) else { return [] }
        let complete = data[data.startIndex...end]
        offset += UInt64(complete.count)
        return complete.split(separator: 0x0a).compactMap { line in
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let seq = (object["seq"] as? NSNumber)?.uint64Value,
                  let type = object["type"] as? String else { return nil }
            return Event(seq: seq, type: type, watcher: (object["watcher"] as? NSNumber)?.int32Value,
                         object: object)
        }
    }

    /// The sequence number of the last complete event, or 0 for none.
    static func lastSeq(in url: URL) -> UInt64 {
        var reader = EventLogReader(url: url)
        return reader.next().last?.seq ?? 0
    }

    /// The cursor to hand out for a running watcher, or nil when it has no
    /// event file: it was started by a swift-ember that did not write one.
    static func cursor(pid: Int32, events url: URL) -> EventCursor? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return EventCursor(pid: pid, seq: lastSeq(in: url))
    }
}

/// `swift-ember wait`: block until the background watcher reports the outcome
/// of a save, then print it as one JSON object and exit with a code that says
/// which kind of outcome it was.
public enum Wait {
    public enum Outcome: String, Sendable {
        case reloaded
        case rebuilt
        /// A reported failure or rejection was taken back: the file is the
        /// running app's content again and nothing is pending, so the app
        /// already matches the sources.
        case unchanged
        case rebuildRequired = "rebuild_required"
        case rebuildFailed = "rebuild_failed"
        case error
        case sessionUncertain = "session_uncertain"
        case timedOut = "timed_out"
        case notRunning = "not_running"

        public var exitCode: Int32 {
            switch self {
            case .reloaded, .rebuilt, .unchanged: 0
            case .rebuildRequired, .rebuildFailed: 2
            case .error, .sessionUncertain: 3
            case .timedOut: 4
            case .notRunning: 5
            }
        }
    }

    struct Watcher {
        let pid: Int32
        let events: URL
    }

    struct Probe {
        let watcher: Watcher?
        /// A `start`, `stop` or restart holds the session lock. While it
        /// does, a missing or stopping watcher may be about to be replaced.
        let changing: Bool
    }

    /// The deciding event, if `event` is one. Not deciding: a rejection the
    /// watcher is about to rebuild for, whose rebuild reports the result; a
    /// failed source scan, which the watcher retries on its own and which is
    /// not about any one save; and `stopped`, since a restart stops the
    /// watcher it replaces -- whether anything is still running decides that.
    static func outcome(of event: EventLogReader.Event) -> Outcome? {
        switch event.type {
        case "reloaded": .reloaded
        case "unchanged": .unchanged
        case "rebuild_completed": .rebuilt
        case "rebuild_required": (event.object["rebuilding"] as? Bool == true) ? nil : .rebuildRequired
        case "rebuild_failed": .rebuildFailed
        case "error": event.object["stage"] as? String == "watch" ? nil : .error
        case "session_uncertain": .sessionUncertain
        default: nil
        }
    }

    public static func run(options: Options) -> Int32 {
        run(after: options.waitCursor, timeout: options.waitTimeout) {
            Probe(watcher: Lifecycle.runningSession(options: options).map {
                Watcher(pid: $0.pid, events: $0.session.eventsURL)
            }, changing: Lifecycle.isChanging(options: options))
        }
    }

    static func run(
        after requested: EventCursor?, timeout: TimeInterval, poll: TimeInterval = 0.05,
        output: @Sendable (Data) -> Void = CLIJSON.writeToStdout,
        probe: () -> Probe
    ) -> Int32 {
        var cursor = requested
        var earlier: [EventLogReader.Event] = []

        func finish(_ outcome: Outcome, event: EventLogReader.Event? = nil, reason: String? = nil) -> Int32 {
            var document: [String: Any] = [
                "v": CLIJSON.version, "type": "wait", "outcome": outcome.rawValue,
                "events": earlier.map(\.object),
            ]
            if let cursor { document["cursor"] = cursor.description }
            if let event { document["event"] = event.object }
            if let reason { document["reason"] = reason }
            if var line = try? JSONSerialization.data(withJSONObject: document, options: [.sortedKeys]) {
                line.append(0x0a)
                output(line)
            }
            return outcome.exitCode
        }

        var reader: EventLogReader?
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            // Probed before reading, so a watcher that reported and then went
            // away has its last events read before it is called gone.
            let state = probe()
            if let watcher = state.watcher {
                guard FileManager.default.fileExists(atPath: watcher.events.path) else {
                    return finish(.notRunning, reason: """
                        pid \(watcher.pid) was started by a swift-ember that writes no event file; \
                        stop and start it again
                        """)
                }
                if reader?.url != watcher.events { reader = EventLogReader(url: watcher.events) }
                // No cursor means "from now". It is only safe before the save,
                // which is why `start`, `status` and every result hand one out.
                if cursor == nil {
                    cursor = EventCursor(pid: watcher.pid, seq: EventLogReader.lastSeq(in: watcher.events))
                }
            }
            if var current = reader, var position = cursor {
                for event in current.next() {
                    // A watcher other than the cursor's -- one that replaced
                    // it -- has said nothing the cursor has seen.
                    let pid = event.watcher ?? position.pid
                    if pid != position.pid { position = EventCursor(pid: pid, seq: 0) }
                    guard event.seq > position.seq else { continue }
                    position = EventCursor(pid: pid, seq: event.seq)
                    cursor = position
                    if let outcome = outcome(of: event) {
                        return finish(outcome, event: event)
                    }
                    earlier.append(event)
                }
                reader = current
            }
            if state.watcher == nil && !state.changing {
                return finish(.notRunning)
            }
            if Date() >= deadline {
                return finish(.timedOut)
            }
            Thread.sleep(forTimeInterval: poll)
        }
    }
}
