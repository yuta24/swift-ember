import Foundation
import Testing
@testable import EmberDaemon

/// More callers than the cooperative pool has threads, each blocking in
/// `runSeparated` on a child that fills its stderr pipe. Reading the streams on
/// `DispatchQueue.global()` deadlocked this: every cooperative thread waited on
/// a read the global queue had no thread left to run.
///
/// Against that code this test hangs rather than fails: the time limit is
/// enforced from the same starved pool and never fires. The CI job timeout is
/// what catches a regression; the limit stays for the partial cases.
@Test(.timeLimit(.minutes(1)))
func separatedReadsDoNotStarveWhenEveryCooperativeThreadIsWaiting() async throws {
    let callers = ProcessInfo.processInfo.activeProcessorCount * 4
    let results = try await withThrowingTaskGroup(of: Subprocess.SeparatedResult.self) { group in
        for _ in 0..<callers {
            group.addTask {
                try Subprocess.runSeparated(
                    "/usr/bin/perl",
                    arguments: ["-e", "print STDERR 'x' x 300000; print STDOUT 'done'; exit 0"])
            }
        }
        return try await group.reduce(into: []) { $0.append($1) }
    }
    #expect(results.count == callers)
    #expect(results.allSatisfy {
        $0.exitCode == 0 && $0.standardOutput == "done" && $0.standardError.utf8.count == 300_000
    })
}
