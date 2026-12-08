import Foundation

/// Runs work that blocks -- a subprocess, a compiler -- on a thread of its
/// own, and suspends the caller until it is done.
///
/// A synchronous wait inside async code holds a thread of Swift concurrency's
/// cooperative pool, which has only as many threads as the machine has cores.
/// A few such waits running at once leave nothing for anything else that is
/// only awaiting, which is how a timing test waited 30 to 50 seconds to be
/// scheduled on a three-core CI runner. A `Thread` comes from neither the
/// cooperative pool nor GCD.
///
/// At most one piece of work per core runs at a time; the rest wait suspended,
/// holding no thread. Without the limit nothing bounded them at all: the
/// end-to-end tests started 40 compilers at once on a ten-core machine, and on
/// a three-core runner the whole suite went silent for half a minute at a time.
package func awaitBlocking<T: Sendable>(
    _ name: String = "dev.swift-ember.blocking",
    _ work: @escaping @Sendable () throws -> T
) async throws -> T {
    await BlockingSlots.shared.acquire()
    defer { BlockingSlots.shared.release() }
    return try await withCheckedThrowingContinuation { continuation in
        let thread = Thread {
            continuation.resume(with: Result { try work() })
        }
        thread.name = name
        thread.start()
    }
}

/// A counting semaphore that suspends instead of blocking.
private final class BlockingSlots: @unchecked Sendable {
    static let shared = BlockingSlots(count: max(2, ProcessInfo.processInfo.activeProcessorCount))

    private let lock = NSLock()
    private var available: Int
    private var waiting: [CheckedContinuation<Void, Never>] = []

    private init(count: Int) { available = count }

    func acquire() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if available > 0 {
                available -= 1
                lock.unlock()
                continuation.resume()
            } else {
                waiting.append(continuation)
                lock.unlock()
            }
        }
    }

    func release() {
        lock.lock()
        if waiting.isEmpty {
            available += 1
            lock.unlock()
        } else {
            let next = waiting.removeFirst()
            lock.unlock()
            next.resume()
        }
    }
}
