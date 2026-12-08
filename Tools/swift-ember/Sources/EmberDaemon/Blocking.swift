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
package func awaitBlocking<T: Sendable>(
    _ name: String = "dev.swift-ember.blocking",
    _ work: @escaping @Sendable () throws -> T
) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        let thread = Thread {
            continuation.resume(with: Result { try work() })
        }
        thread.name = name
        thread.start()
    }
}
