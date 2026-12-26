import Foundation
import EmberCore
import EmberDaemon

/// DESIGN.md section 21. Every check reports what it looked at, so a failure
/// tells the developer where to go rather than only that something is wrong.
public enum Doctor {
    public static func run(
        context: BuildContext, project: XcodeProject.Resolved? = nil, manifestCacheDirectory: URL,
        json: Bool = false
    ) -> Bool {
        run(context: context, project: project, manifestCacheDirectory: manifestCacheDirectory,
            json: json, output: CLIJSON.writeToStdout)
    }

    /// `doctor --json` when there is no build context to check: still one
    /// document, so a caller parsing stdout learns why rather than nothing.
    public static func reportUnresolved(_ reason: String) {
        reportUnresolved(reason, output: CLIJSON.writeToStdout)
    }

    static func reportUnresolved(_ reason: String, output: @Sendable (Data) -> Void) {
        let report = DoctorReport(json: true)
        report.check("Build context", .fail, reason)
        report.finish(ready: false, output: output)
    }

    static func run(
        context: BuildContext, project: XcodeProject.Resolved?, manifestCacheDirectory: URL,
        json: Bool, output: @Sendable (Data) -> Void
    ) -> Bool {
        let report = DoctorReport(json: json)
        var ok = true

        func check(_ label: String, _ detail: String?, passed: Bool) {
            report.check(label, passed ? .ok : .fail, detail ?? "")
            if !passed { ok = false }
        }

        let xcode = shell("/usr/bin/xcode-select", ["-p"])
        check("Xcode", xcode, passed: !xcode.isEmpty)

        let version = shell(context.swiftCompilerPath, ["--version"]).split(separator: "\n").first.map(String.init) ?? ""
        check("Swift toolchain", version, passed: version.contains(context.swiftCompilerVersion) || !version.isEmpty)

        if let device = context.deviceIdentifier {
            let (detail, passed) = physicalDeviceCheck(device, devices: CoreDevice.list())
            check("Physical device", detail, passed: passed)
            check("Patch signing", context.codeSigningIdentity ?? "pass --signing-identity or configure Development signing",
                  passed: context.codeSigningIdentity?.isEmpty == false)
        } else if let simulator = context.simulatorIdentifier {
            let devices = shell("/usr/bin/xcrun", ["simctl", "list", "devices"])
            let line = devices.split(separator: "\n").first { $0.contains(simulator) }.map(String.init)
            check("Simulator", line ?? "boot the selected simulator \(simulator)",
                  passed: line?.contains("(Booted)") == true)
        } else {
            let booted = shell("/usr/bin/xcrun", ["simctl", "list", "devices", "booted"])
            let hasDevice = booted.contains("Booted")
            check("Simulator", hasDevice ? "a device is booted" : "boot a simulator", passed: hasDevice)
        }

        let binary = context.linkTarget
        let built = FileManager.default.fileExists(atPath: binary)
        let buildHint = project == nil ? "build the app first"
            : "build the selected app first. \(XcodeProject.derivedDataPathHint)"
        check("App binary", built ? binary : "missing at \(binary). \(buildHint)", passed: built)

        let ownership = watchedModules(context: context, cacheDirectory: manifestCacheDirectory)
        let watched = ownership.modules
        let watchesAppModule = watched.contains(context.moduleName)
        check("Watched modules", watched.isEmpty
              ? "no watched Swift sources resolved to a module"
              : watched.joined(separator: ", "),
              passed: !watched.isEmpty)
        if !ownership.failures.isEmpty {
            report.check("Source modules", .warn, "\(ownership.failures.count) unresolved Swift source(s)")
            for failure in ownership.failures { report.note(failure) }
        }

        // The two settings that decide whether hot reload can work at all.
        var keys = 0
        if built {
            let symbols = shell("/usr/bin/xcrun", ["nm", "-gU", binary])
            keys = symbols.split(separator: "\n").filter { $0.hasSuffix("Tx") }.count
        }
        check("Replacement keys", keys > 0 ? "\(keys) exported"
              : "none exported; the settings above may be right but the built binary disagrees, so rebuild",
              passed: keys > 0)

        // Per module, because a project is rarely one. Xcode does not pass
        // OTHER_SWIFT_FLAGS into Swift package targets, so a package can sit
        // in a correctly configured project exporting nothing -- and an edit
        // in it would otherwise just appear to do nothing.
        if built {
            let inventory = ModuleInventory.read(from: binary)
            report.modules = inventory.patchableModules.map {
                DoctorDocument.Module(name: $0, keys: inventory.keys[$0] ?? 0)
            }
            if inventory.patchableModules.isEmpty {
                report.text("  no module exports replacement keys")
            } else {
                for module in inventory.patchableModules {
                    report.text("  \(module.padding(toLength: 20, withPad: " ", startingAt: 0))"
                                + "\(inventory.keys[module] ?? 0) keys")
                }
                report.text("  a module missing from this list cannot be patched; see")
                report.text("  integrations/xcode/Package.md")
            }

            let absent = watched.filter { !inventory.isPatchable($0) }
            check("Watched module keys", absent.isEmpty
                  ? "every watched module exports replacement keys"
                  : "missing from: \(absent.joined(separator: ", ")); configure those targets and rebuild",
                  passed: absent.isEmpty)

            // Asked of the compiler rather than of the settings, and per module,
            // because a local package needs the flag in its own manifest. A
            // type-check of one import line answers it exactly; counting
            // private keys would not, since a module with no private
            // declarations exports none either way.
            // Only inspect modules reachable from the configured source roots.
            // An application can contain unrelated package modules that are
            // intentionally not configured for Ember; reporting those made a
            // working package-only watch look broken.
            let inspected = watched.filter(inventory.isPatchable)
            let missing = inspected.filter { !acceptsPrivateImport($0, context) }
            check("Private imports", missing.isEmpty
                  ? "every watched patchable module accepts @_private"
                  : "missing from: \(missing.joined(separator: ", ")); add -Xfrontend -enable-private-imports and rebuild",
                  passed: missing.isEmpty)
            if !missing.isEmpty {
                report.note("without it a patch cannot reach a `private` declaration, and")
                report.note("most bodies in most types touch private state.")
            }

            let directory = manifestCacheDirectory.appendingPathComponent("doctor-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let compiler = PatchCompiler(context: context, workDirectory: directory)
            var resolver = ModuleResolver(context: context, cacheDirectory: manifestCacheDirectory)
            var failures: [String] = []
            var skipped: [String] = []
            for module in inspected {
                guard let resolution = ownership.resolutions[module] else { continue }
                switch compiler.checkImport(resolution, resolver: &resolver) {
                case .passed: break
                case .unchecked(let reason): skipped.append("\(module) not checked (\(reason))")
                case .failed(let reason): failures.append("\(module)\n\(reason)")
                }
            }
            if !report.patchImports(inspected, failures: failures, skipped: skipped) { ok = false }
        }

        let sourcesExist = context.sourceRoots.allSatisfy { FileManager.default.fileExists(atPath: $0) }
        check("Sources", context.sourceRoots.joined(separator: ", "), passed: sourcesExist)
        if !context.buildOutputPaths.isEmpty {
            check("Ignored build outputs", context.buildOutputPaths.joined(separator: ", "), passed: true)
        }

        // With a real project the settings can be checked before anything is
        // built, which turns "the patch would not have loaded" into "this
        // configuration is not set up", named per setting.
        if let project {
            if watchesAppModule {
                check("Optimisation", project.optimisationDisabled
                      ? "-Onone" : "set SWIFT_OPTIMIZATION_LEVEL = -Onone; replacement dispatch does not survive optimisation",
                      passed: project.optimisationDisabled)
                check("Testability", project.testabilityEnabled
                      ? "SWIFT_ENABLE_TESTABILITY = YES"
                      : "set SWIFT_ENABLE_TESTABILITY = YES, or the replacement keys stay hidden",
                      passed: project.testabilityEnabled)
                check("Implicit dynamic", project.implicitDynamicEnabled
                      ? "-Xfrontend -enable-implicit-dynamic"
                      : "add -Xfrontend -enable-implicit-dynamic to OTHER_SWIFT_FLAGS",
                      passed: project.implicitDynamicEnabled)
            }
            // Not a pass/fail. When the runtime arrives as the EmberRuntime
            // package product it is enabled by the package manifest, not by
            // the app's own conditions -- Xcode does not propagate an app
            // target's compilation conditions into package targets. Failing on
            // this told projects with a perfectly working runtime that they
            // were not ready. It still matters for an app that compiles the
            // runtime sources itself, or that guards its own call sites.
            report.check("Conditions", .info, project.runtimeEnabled
                         ? "EMBER_ENABLED is defined for the app target"
                         : "EMBER_ENABLED is not set; only needed if the app has its own #if")
            if watchesAppModule && !project.declaredConfigured {
                report.hint("""
                For manual Debug setup, see "Set Debug Build Settings" in README.md.
                To apply the settings together, use swift-ember init or
                integrations/xcode/Ember.xcconfig.
                """)
            }
        }

        report.finish(ready: ok, output: output)
        return ok
    }

    /// Whether `requested`, a CoreDevice identifier or a UDID, names a
    /// connected physical device, and what to say about it either way.
    static func physicalDeviceCheck(_ requested: String, devices: [CoreDevice]?) -> (String, Bool) {
        guard let devices else {
            return ("devicectl could not list devices; connect and unlock \(requested)", false)
        }
        guard let device = devices.first(where: { $0.matches(requested) }) else {
            return ("\(requested) is not a device devicectl knows; pair, connect and unlock it, "
                    + "and pass its CoreDevice identifier or UDID", false)
        }
        guard device.physical else {
            return ("\(device.summary) is not a physical device; use --simulator for a Simulator", false)
        }
        guard device.connected else {
            return ("\(device.summary) is not connected; connect and unlock it", false)
        }
        return ("\(device.summary) connected", true)
    }

    /// Modules reachable from the exact roots the user asked Ember to watch.
    /// Kept separate from the binary inventory: the latter contains every
    /// linked package, including modules no watched file can ever belong to.
    static func watchedModules(
        context: BuildContext, cacheDirectory: URL
    ) -> (modules: [String], failures: [String], resolutions: [String: ModuleResolver.Resolution]) {
        var resolver = ModuleResolver(context: context, cacheDirectory: cacheDirectory)
        let sourceFilter = SourcePathFilter(excluding: context.unwatchedSourcePaths.map {
            URL(fileURLWithPath: $0)
        })
        var resolutions: [String: ModuleResolver.Resolution] = [:]
        var failures = Set<String>()

        func inspect(_ file: URL) {
            switch resolver.membership(of: file) {
            case .patchable(let resolution): resolutions[resolution.module] = resolution
            case .test: break
            case .unresolved(let error): failures.insert(error.description)
            }
        }

        for path in context.sourceRoots {
            let root = URL(fileURLWithPath: path).standardizedFileURL
            guard !sourceFilter.excludes(root) else { continue }
            if root.pathExtension == "swift" {
                if FileManager.default.fileExists(atPath: root.path) {
                    inspect(root)
                }
                continue
            }

            guard let walker = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]) else { continue }
            for case let file as URL in walker {
                if sourceFilter.excludes(file) {
                    walker.skipDescendants()
                    continue
                }
                guard file.pathExtension == "swift",
                      (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                inspect(file)
            }
        }
        return (resolutions.keys.sorted(), failures.sorted(), resolutions)
    }

    /// Whether `module` was built for private imports, asked by compiling the
    /// one line that needs it.
    ///
    /// The source file named does not have to exist: the import is rejected for
    /// the module, not for the file, so any name answers the question.
    private static func acceptsPrivateImport(_ module: String, _ context: BuildContext) -> Bool {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ember-doctor-\(UUID().uuidString)")
        guard (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil
        else { return true }
        defer { try? FileManager.default.removeItem(at: directory) }

        let probe = directory.appendingPathComponent("Probe.swift")
        guard (try? "@_private(sourceFile: \"Probe.swift\") @testable import \(module)\n"
            .write(to: probe, atomically: true, encoding: .utf8)) != nil else { return true }

        var arguments = ["-typecheck", "-Onone",
                         "-target", context.targetTriple, "-sdk", context.sdkPath]
        for path in context.moduleSearchPaths { arguments += ["-I", path] }
        for path in context.frameworkSearchPaths { arguments += ["-F", path] }
        arguments.append(probe.path)

        let output = shell(context.swiftCompilerPath, arguments)
        return !output.contains("was not compiled for private import")
    }

    private static func shell(_ executable: String, _ arguments: [String]) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        // Merged: a diagnostic this reads -- "was not compiled for private
        // import" -- arrives on stderr, and dropping it made the probe below
        // report every project as configured.
        process.standardError = pipe
        guard (try? process.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}

/// Prints each line as the check runs, as `doctor` always has, or keeps them
/// for one JSON document at the end.
final class DoctorReport {
    let json: Bool
    private var checks: [DoctorDocument.Check] = []
    private var hints: [String] = []
    var modules: [DoctorDocument.Module]?

    init(json: Bool) { self.json = json }

    func check(_ name: String, _ status: DoctorDocument.Status, _ detail: String) {
        checks.append(DoctorDocument.Check(name: name, status: status, detail: detail, notes: []))
        guard !json else { return }
        let mark = switch status {
        case .ok: "OK"
        case .fail: "FAIL"
        case .warn: "WARN"
        case .info: "--"
        }
        print(name.padding(toLength: 22, withPad: " ", startingAt: 0)
              + mark.padding(toLength: 6, withPad: " ", startingAt: 0) + detail)
    }

    func patchImports(_ modules: [String], failures: [String], skipped: [String]) -> Bool {
        if !failures.isEmpty {
            check("Patch imports", .fail, failures.joined(separator: "\n"))
        } else if !skipped.isEmpty || modules.isEmpty {
            check("Patch imports", skipped.isEmpty ? .info : .warn,
                  "checked \(modules.count - skipped.count) of \(modules.count) watched patchable modules")
        } else {
            check("Patch imports", .ok, modules.joined(separator: ", "))
        }
        for line in skipped { note(line) }
        return failures.isEmpty
    }

    /// An indented line under the last check, and part of it in JSON.
    func note(_ line: String) {
        if json {
            checks[checks.count - 1].notes.append(line)
        } else {
            print("  \(line)")
        }
    }

    /// A line for people only: JSON carries the same thing as data.
    func text(_ line: String) {
        if !json { print(line) }
    }

    func hint(_ paragraph: String) {
        hints.append(paragraph)
        if !json { print("\n" + paragraph) }
    }

    func finish(ready: Bool, output: @Sendable (Data) -> Void) {
        guard json else {
            print()
            print(ready ? "Ready." : "Not ready.")
            return
        }
        CLIJSON.write(DoctorDocument(ready: ready, checks: checks, modules: modules, hints: hints), to: output)
    }
}

struct DoctorDocument: Encodable {
    enum Status: String, Encodable {
        case ok, fail, warn, info
    }

    struct Check: Encodable {
        let name: String
        let status: Status
        let detail: String
        var notes: [String]
    }

    struct Module: Encodable {
        let name: String
        let keys: Int
    }

    let v = CLIJSON.version
    let type = "doctor"
    let ready: Bool
    let checks: [Check]
    /// Every module in the built binary that exports replacement keys; absent
    /// when there is no binary to read.
    let modules: [Module]?
    let hints: [String]
}
