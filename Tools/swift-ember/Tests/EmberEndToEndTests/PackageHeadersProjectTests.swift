import Foundation
import Testing
import EmberCore
import EmberDaemon

/// Patches against `examples/PackageHeadersApp`, whose bridging header reads
/// Swift package headers: a remote package's public header, a local
/// package's public header in a directory whose name has a space, and an
/// Objective-C package module imported with `@import`. None of those
/// packages ships a module map; SwiftPM generates one under DerivedData, and
/// no build setting of the app names any of them.
///
/// The app has an Objective-C class and a C function, so its build leaves an
/// argument file for each language its Clang compiles read
/// (`Objects-normal/<arch>/<hash>-common-args.resp`); they differ only in
/// flags such as `-fobjc-arc`.
/// Each patch first compiles with the settings it always had, fails on the
/// bridging header, and compiles again with that file's `-I` and
/// `-fmodule-map-file` arguments. Nothing is remembered, so every save
/// compiles twice.
///
/// Needs a Debug build for the iOS Simulator of a copy of the example:
/// `EMBER_PACKAGE_HEADERS_ROOT` names the copy and
/// `EMBER_PACKAGE_HEADERS_DERIVED_DATA` the DerivedData. Without both it is
/// skipped. `examples/PackageHeadersApp/check.sh` makes the copy, builds it,
/// and sets them.
@Suite(.serialized, .enabled(if: PackageHeadersApp.copy != nil, "run examples/PackageHeadersApp/check.sh"))
struct PackageHeadersProjectTests {
    @Test func anAppBodyBehindPackageHeadersCompiles() async throws {
        let patcher = try await PackageHeadersApp.Patcher()
        for body in ["_ = model.total()", "_ = model.total() + Int(remote_total())"] {
            let outcome = try await patcher.save(body)
            #expect(outcome.linked, "expected the save to compile and link, got: \(outcome.result)")
            #expect(outcome.compiles == 2, "the save compiled \(outcome.compiles) times")
        }
    }

    /// Without the argument file there is nothing to retry with: one compile,
    /// and the advice says where the file would be. Once it is back, the next
    /// save and doctor's import check pass without restarting anything.
    @Test func aMissingArgumentFileIsReportedAndRecoveredFrom() async throws {
        let patcher = try await PackageHeadersApp.Patcher()
        let files = try PackageHeadersApp.argumentFiles(patcher.context)
        try #require(!files.isEmpty, "the build left no common-args.resp")
        for file in files {
            try FileManager.default.moveItem(atPath: file, toPath: file + ".hidden")
        }
        var restored = false
        func restore() throws {
            guard !restored else { return }
            restored = true
            for file in files { try FileManager.default.moveItem(atPath: file + ".hidden", toPath: file) }
        }
        defer { try? restore() }

        let failed = try await patcher.save("_ = model.total()")
        #expect(!failed.linked)
        #expect(failed.compiles == 1, "the save compiled \(failed.compiles) times")
        #expect(failed.reason.contains("file not found"), "\(failed.reason)")
        #expect(failed.reason.contains("common-args.resp"), "\(failed.reason)")
        guard case .failed(let doctorFailure) = patcher.checkImport() else {
            Issue.record("doctor's import check passed without the argument file")
            return
        }
        #expect(doctorFailure.contains("common-args.resp"))

        try restore()
        let recovered = try await patcher.save("_ = model.total() + 2")
        #expect(recovered.linked, "expected the save to compile and link, got: \(recovered.result)")
        #expect(recovered.compiles == 2, "the save compiled \(recovered.compiles) times")
        guard case .passed = patcher.checkImport() else {
            Issue.record("doctor's import check failed after the argument file came back")
            return
        }
    }
}

enum PackageHeadersApp {
    static var copy: (root: URL, derivedData: String)? {
        let environment = ProcessInfo.processInfo.environment
        guard let root = environment["EMBER_PACKAGE_HEADERS_ROOT"], !root.isEmpty,
              let derivedData = environment["EMBER_PACKAGE_HEADERS_DERIVED_DATA"], !derivedData.isEmpty
        else { return nil }
        // Refuse the checkout itself: these tests rewrite its sources.
        let checkout = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("examples/PackageHeadersApp").standardizedFileURL.path
        guard URL(fileURLWithPath: root).standardizedFileURL.path != checkout else { return nil }
        return (URL(fileURLWithPath: root, isDirectory: true), derivedData)
    }

    /// The app target's argument files for the architecture being patched.
    static func argumentFiles(_ context: BuildContext) throws -> [String] {
        let target = try #require(context.xcodeSourceTargets?.first { $0.module == context.moduleName })
        let arch = String(context.targetTriple.prefix { $0 != "-" })
        let objects = URL(fileURLWithPath: target.directory).appendingPathComponent("Objects-normal/\(arch)")
        return try FileManager.default.contentsOfDirectory(atPath: objects.path)
            .filter { $0.hasSuffix("-common-args.resp") }
            .map { objects.appendingPathComponent($0).path }
    }

    /// Runs saves of `Sources/Summary.swift` through the watcher's own
    /// pipeline, from `XcodeProject.resolve` to a linked patch, and stops
    /// before delivery, where a simulator would be needed.
    final class Patcher {
        let root: URL
        let context: BuildContext
        let recorder: CompilerRecorder
        let work: URL
        let server: IPCServer
        let coordinator: PatchCoordinator
        let delivered = DeliveredImages()
        let file: URL
        let original: String

        init() async throws {
            let (root, derivedData) = try #require(PackageHeadersApp.copy)
            self.root = root
            let sources = [root.appendingPathComponent("Sources").path]
            let project = XcodeProject(
                container: .project(root.appendingPathComponent("PackageHeadersApp.xcodeproj").path),
                scheme: "PackageHeadersApp", derivedDataPath: derivedData)
            var context = try project.resolve(sourceRoots: sources).context
            recorder = try CompilerRecorder(wrapping: context.swiftCompilerPath)
            context.swiftCompilerPath = recorder.path
            self.context = context
            work = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("ember-package-headers-\(UUID().uuidString)", isDirectory: true)
            server = try IPCServer()
            let delivered = delivered
            coordinator = PatchCoordinator(
                context: context, server: server, workDirectory: work,
                deliver: { image in
                    delivered.record(image)
                    throw EmberError(stage: .transfer, subject: image.lastPathComponent,
                                     reason: "stopped by the test after linking", recovery: .restart)
                })
            try await coordinator.primeBaselines(from: sources.map { URL(fileURLWithPath: $0) })
            file = root.appendingPathComponent("Sources/Summary.swift")
            original = try String(contentsOf: file, encoding: .utf8)
        }

        deinit {
            server.stop()
            try? FileManager.default.removeItem(at: work)
        }

        struct Save {
            let result: String
            let reason: String
            let linked: Bool
            let compiles: Int
        }

        /// Adds `line` after `let model = AppModel()` and saves.
        func save(_ line: String) async throws -> Save {
            let anchor = "let model = AppModel()\n"
            try #require(original.contains(anchor), "the example no longer contains the text this test edits")
            try original.replacingOccurrences(of: anchor, with: anchor + "        \(line)\n")
                .write(to: file, atomically: true, encoding: .utf8)
            let before = delivered.images.count
            let outcome = await coordinator.handle(change: file)
            // The copy is this run's alone, but the next case starts from it.
            try original.write(to: file, atomically: true, encoding: .utf8)
            var reason = ""
            if case .rejected(let error) = outcome { reason = error.reason }
            let linked = reason == "stopped by the test after linking" && delivered.images.count == before + 1
            return Save(result: "\(outcome)", reason: reason, linked: linked,
                        compiles: recorder.takeCompiles().count)
        }

        /// What doctor's "Patch imports" check runs for the app module.
        func checkImport() -> PatchCompiler.ImportCheck {
            let compiler = PatchCompiler(context: context, workDirectory: work.appendingPathComponent("doctor"))
            var resolver = ModuleResolver(context: context, cacheDirectory: work.appendingPathComponent("cache"))
            guard case .success(let resolution) = resolver.resolve(file) else {
                return .failed("the example's source did not resolve to a module")
            }
            let check = compiler.checkImport(resolution, resolver: &resolver)
            // Its compiles are not the next save's.
            _ = recorder.takeCompiles()
            return check
        }
    }
}

final class DeliveredImages: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [URL] = []

    func record(_ image: URL) { lock.withLock { recorded.append(image) } }
    var images: [URL] { lock.withLock { recorded } }
}
