import Foundation

/// Suspends until `condition` holds, or `timeout` has passed.
///
/// A deadline, not a count of short sleeps. With the suite running in
/// parallel on a three-core CI runner busy with compilers, a hundred 20 ms
/// sleeps ran out before the work they waited for got the CPU, and tests
/// failed on timing rather than on what they check. The assertion after the
/// wait still decides the test; this only stops waiting earlier when it can.
func eventually(timeout: Duration = .seconds(30), every interval: Duration = .milliseconds(20),
                _ condition: () -> Bool) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while !condition(), clock.now < deadline {
        try await Task.sleep(for: interval)
    }
}
