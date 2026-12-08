import CoreServices
import Foundation
import EmberCore

/// Wakes the polling loop early when FSEvents reports activity under a root.
///
/// FSEvents is a hint here, never the record. It watches directories by path,
/// so an editor's atomic save --- a temporary file renamed over the original,
/// the reason `FileWatcher` does not hold descriptors --- is just more activity
/// in the same directory. But events can be coalesced, dropped, or missing on
/// some volumes, so a wake only means "scan now": the scan decides what
/// changed, exactly as a timed poll does, and the timed poll still runs. A
/// missed or spurious event can therefore cost latency or one scan, and
/// nothing else.
final class SourceEvents: @unchecked Sendable {
    /// Long enough to let an atomic save finish its rename before the scan,
    /// short enough to be invisible next to the 350 ms reload behind it.
    static let latency: CFTimeInterval = 0.02

    private final class Box {
        let relevant: ([String]) -> Bool
        let wake: () -> Void
        init(relevant: @escaping ([String]) -> Bool, wake: @escaping () -> Void) {
            self.relevant = relevant
            self.wake = wake
        }
    }

    private let queue = DispatchQueue(label: "dev.swift-ember.source-events")
    private var stream: FSEventStreamRef?
    private let box: Box

    /// Nil if the stream could not be created or started; the caller then
    /// relies on polling alone, as it did before this existed.
    init?(roots: [URL], sourceFilter: SourcePathFilter, wake: @escaping @Sendable () -> Void) {
        let mapped = roots.map { root -> (real: String, original: String) in
            let original = root.standardizedFileURL.path
            let real = root.resolvingSymlinksInPath().standardizedFileURL.path
            return (real, original)
        }
        box = Box(relevant: { paths in
            paths.contains { Self.isRelevant($0, roots: mapped, sourceFilter: sourceFilter) }
        }, wake: wake)

        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(box).toOpaque(),
            retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let box = Unmanaged<Box>.fromOpaque(info).takeUnretainedValue()
            let array = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as NSArray
            let strings = (array as? [String]) ?? []
            if strings.count < count || box.relevant(strings) { box.wake() }
        }
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault, callback, &context,
            mapped.map(\.original) as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            Self.latency,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes))
        else { return nil }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        self.stream = stream
    }

    deinit { stop() }

    func stop() {
        queue.sync {
            guard let stream else { return }
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
    }

    /// Whether activity at `path` could concern a watched source.
    ///
    /// Only filters wakes, so erring toward true is free and erring toward
    /// false costs at most one polling interval. Paths arrive with symlinks
    /// resolved (`/private/var` for `/var`), so they are mapped back onto the
    /// configured root before the exclusion check, which is spelled in the
    /// configured form. Hidden directories are skipped the way the scan skips
    /// them, which keeps an in-tree `.build` from waking the loop on every
    /// compiler write.
    static func isRelevant(_ path: String, roots: [(real: String, original: String)],
                           sourceFilter: SourcePathFilter) -> Bool {
        var path = path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        for root in roots {
            for prefix in [root.real, root.original] {
                guard path == prefix || path.hasPrefix(prefix + "/") else { continue }
                let relative = String(path.dropFirst(prefix.count))
                let components = relative.split(separator: "/")
                if components.contains(where: { $0.hasPrefix(".") }) { return false }
                let configured = root.original + relative
                return !sourceFilter.excludes(standardizedPath: configured)
            }
        }
        // Outside every root as spelled, e.g. a root reached through a
        // symlink this mapping did not anticipate. Wake rather than guess.
        return true
    }
}

/// A one-slot wake-up for the polling loop: either the interval passes or
/// someone signals, whichever is first. A signal with nobody waiting is kept,
/// so an event that lands while a scan is running is not lost.
final class PollWakeup: @unchecked Sendable {
    /// Serial, and so overcommit: its timer fires even when every thread of
    /// the cooperative pool is blocked, which `DispatchQueue.global()` does
    /// not promise (see `Subprocess.runSeparated`).
    private let timers = DispatchQueue(label: "dev.swift-ember.poll-wakeup")
    private let lock = NSLock()
    private var pending = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var round: UInt64 = 0

    func signal() {
        let resumed: CheckedContinuation<Void, Never>? = lock.withLock {
            if let waiter {
                self.waiter = nil
                return waiter
            }
            pending = true
            return nil
        }
        resumed?.resume()
    }

    func wait(for interval: Duration) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let immediate: Bool = lock.withLock {
                if pending {
                    pending = false
                    return true
                }
                round &+= 1
                let current = round
                waiter = continuation
                let components = interval.components
                let seconds = Double(components.seconds)
                    + Double(components.attoseconds) / 1e18
                timers.asyncAfter(deadline: .now() + seconds) { [weak self] in
                    self?.expire(current)
                }
                return false
            }
            if immediate { continuation.resume() }
        }
    }

    private func expire(_ expected: UInt64) {
        let resumed: CheckedContinuation<Void, Never>? = lock.withLock {
            guard round == expected, let waiter else { return nil }
            self.waiter = nil
            return waiter
        }
        resumed?.resume()
    }
}
