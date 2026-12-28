import Foundation
import EmberCore

/// Compiles generated replacement source into a loadable image, using the same
/// toolchain and configuration as the running binary (PRD.md FR-6).
public struct PatchCompiler: Sendable {
    public let context: BuildContext
    public let workDirectory: URL
    /// Maps that resolved a missing module, so the next save does not search
    /// DerivedData and every local package again.
    private let moduleMaps = ModuleMapCache()

    public init(context: BuildContext, workDirectory: URL) {
        self.context = context
        self.workDirectory = workDirectory
    }

    public struct Artifact: Sendable {
        public let generation: UInt64
        public let sourceURLs: [URL]
        public var sourceURL: URL { sourceURLs[0] }
        public let imageURL: URL
    }

    /// One original module's generated sources and effective compiler flags.
    /// Several units may be compiled independently and linked into one image,
    /// preserving their language modes without giving up atomic loading.
    public struct CompilationUnit: Sendable {
        public let module: String
        public let sources: [String]
        public let flags: [String]

        public init(module: String, sources: [String], flags: [String]) {
            self.module = module
            self.sources = sources
            self.flags = flags
        }
    }

    /// Two invocations, not one.
    ///
    /// DESIGN.md section 9.2 asks for compile and link timing kept separate,
    /// and section 14 cannot be decided without it: whether to pursue JITLink
    /// or a persistent compiler depends entirely on which of the two dominates.
    /// A single `-emit-library` reports one number for both and guesses at
    /// stage attribution by grepping the output.
    public func compile(source: String, generation: UInt64, flags: [String]? = nil,
                        timeline: StageTimeline) throws -> Artifact {
        try compile(sources: [source], generation: generation, flags: flags, timeline: timeline)
    }

    /// Compiles every original source contribution as one Swift module and
    /// links the resulting whole-module object into one dylib. Separate source
    /// files preserve `@_private(sourceFile:)` scopes; one image is the commit
    /// boundary the runtime can load atomically.
    public func compile(sources: [String], generation: UInt64, flags: [String]? = nil,
                        timeline: StageTimeline) throws -> Artifact {
        try compile(
            units: [CompilationUnit(
                module: context.moduleName,
                sources: sources,
                flags: flags ?? context.extraCompilerFlags)],
            generation: generation,
            timeline: timeline)
    }

    /// Compiles each original module under its own effective flags, then links
    /// every object into one image. A compile or link failure occurs before
    /// the runtime sees anything; a successful batch crosses one `dlopen`
    /// boundary and therefore cannot expose a successful module prefix.
    public func compile(units: [CompilationUnit], generation: UInt64,
                        timeline: StageTimeline) throws -> Artifact {
        guard !units.isEmpty, units.allSatisfy({ !$0.sources.isEmpty }) else {
            throw EmberError(stage: .compile, subject: "source batch",
                             reason: "an atomic patch needs at least one generated source",
                             recovery: .editAndRetry)
        }
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)

        let name = String(format: "Patch_%03llu", generation)
        var sourceURLs: [URL] = []
        var objectURLs: [URL] = []
        let imageURL = workDirectory.appendingPathComponent("\(name).dylib")
        let totalSources = units.reduce(0) { $0 + $1.sources.count }

        let compileStart = DispatchTime.now().uptimeNanoseconds
        do {
            for (unitOffset, unit) in units.enumerated() {
                let unitName = units.count == 1
                    ? name
                    : String(format: "%@_%03d", name, unitOffset + 1)
                let urls = unit.sources.indices.map { sourceOffset in
                    totalSources == 1
                        ? workDirectory.appendingPathComponent("\(name).swift")
                        : workDirectory.appendingPathComponent(
                            String(format: "%@_%03d.swift", unitName, sourceOffset + 1))
                }
                for (source, url) in zip(unit.sources, urls) {
                    try source.write(to: url, atomically: true, encoding: .utf8)
                }
                sourceURLs.append(contentsOf: urls)
                let object = workDirectory.appendingPathComponent("\(unitName).o")
                objectURLs.append(object)
                try compile(frontendArguments(
                    sources: urls, object: object, name: unitName, flags: unit.flags),
                    module: unit.module,
                    subject: unit.sources.count == 1
                        ? "\(unit.module): \(urls[0].lastPathComponent)"
                        : "\(unit.module): \(unit.sources.count) generated sources")
            }
            timeline.record(.compile, since: compileStart, success: true)
        } catch {
            timeline.record(.compile, since: compileStart, success: false)
            throw error
        }

        try run(linkArguments(objects: objectURLs, image: imageURL, name: name),
                stage: .link,
                subject: totalSources == 1 ? sourceURLs[0].lastPathComponent : "\(totalSources) generated sources",
                recovery: .rebuild, timeline: timeline)

        return Artifact(generation: generation, sourceURLs: sourceURLs, imageURL: imageURL)
    }

    private func run(_ arguments: [String], stage: Stage, subject: String,
                     recovery: EmberError.Recovery, timeline: StageTimeline) throws {
        let start = DispatchTime.now().uptimeNanoseconds
        let result = try Subprocess.run(context.swiftCompilerPath, arguments: arguments)
        guard result.exitCode == 0 else {
            timeline.record(stage, since: start, success: false)
            if let explanation = Self.explain(result.combinedOutput) {
                throw EmberError(stage: stage, subject: subject,
                                  reason: explanation, recovery: .rebuild)
            }
            throw EmberError(stage: stage, subject: subject,
                              reason: trim(result.combinedOutput), recovery: recovery)
        }
        timeline.record(stage, since: start, success: true)
    }

    /// A local Swift package can expose a Swift module whose transitive graph
    /// contains a Clang target. Xcode passes that target's module map to the
    /// compile, but `-showBuildSettings` for the application does not report
    /// it. Resolve only the modules the compiler asks for and retry; adding
    /// every map in DerivedData can introduce duplicate modules.
    ///
    /// A header or Clang module that is not found at all, typically a Swift
    /// package's public header read by the bridging header, gets one more
    /// compile with the target's own `common-args.resp` arguments
    /// (`targetHeaderArguments`). Nothing is remembered between saves.
    private func compile(_ initialArguments: [String], module unit: String, subject: String) throws {
        var arguments = initialArguments
        var added: [String: URL] = [:]
        var searched: [String: ModuleMapSearch] = [:]
        var retried = false
        var firstFailure: String?

        while true {
            let result = try Subprocess.run(context.swiftCompilerPath, arguments: arguments)
            if result.exitCode == 0 {
                for (module, map) in added { moduleMaps.store(map, for: module, importedBy: unit) }
                return
            }

            var progressed = false
            for module in Self.missingRequiredModules(in: result.combinedOutput) where searched[module] == nil {
                let search = moduleMap(named: module, importedBy: unit)
                searched[module] = search
                if case .found(let map) = search {
                    added[module] = map
                    arguments += ["-Xcc", "-fmodule-map-file=\(map.path)"]
                    progressed = true
                }
            }
            if progressed { continue }

            if !retried, Self.lacksHeaderOrModule(result.combinedOutput) {
                retried = true
                let extra = targetHeaderArguments(for: unit, excluding: arguments)
                if !extra.isEmpty {
                    firstFailure = result.combinedOutput
                    arguments += extra
                    continue
                }
            }
            // A retry that still fails on the C side, which the added
            // arguments may have caused, reports the setup the developer has;
            // one that got past the headers reports what is left.
            let failure = firstFailure.flatMap { Self.failsOnClangSide(result.combinedOutput) ? $0 : nil }
                ?? result.combinedOutput

            if let explanation = Self.explain(failure) {
                throw EmberError(stage: .compile, subject: subject,
                                  reason: explanation, recovery: .rebuild)
            }
            let output = trim(failure)
            if let setup = Self.explainSetup(failure, searched: searched) {
                throw EmberError(stage: .compile, subject: subject,
                                  reason: output + "\n\n" + setup, recovery: .configure)
            }
            throw EmberError(stage: .compile, subject: subject,
                              reason: output, recovery: .editAndRetry)
        }
    }

    /// Whether an error line says a header or a Clang module was not found.
    static func lacksHeaderOrModule(_ output: String) -> Bool {
        errorMessages(in: output).contains { missingHeader(inMessage: $0) != nil || missingModule(inMessage: $0) != nil }
    }

    /// Whether a failure is not in the patched Swift source: a missing header
    /// or module, a module or bridging header that could not be built or
    /// imported, an error located outside a `.swift` file, or no error located
    /// in one at all (`<unknown>:0: error:`, a bare `error:`, `clang: error:`).
    static func failsOnClangSide(_ output: String) -> Bool {
        if lacksHeaderOrModule(output) { return true }
        let prefixes = ["failed to import bridging header", "redefinition of module", "could not build "]
        var inSwift = false
        for line in output.split(whereSeparator: \.isNewline) {
            guard let message = errorMessage(line) else { continue }
            if prefixes.contains(where: message.hasPrefix) { return true }
            let location = line.dropLast(message.count)
            guard location != "error: ", location != "fatal error: " else { continue }
            // `path:line:col: error: `, cut from the end: a path can contain ':'.
            let path = String(location).replacingOccurrences(
                of: #"(:\d+)+: (fatal )?error: $"#, with: "", options: .regularExpression)
            if path.hasSuffix(".swift") { inSwift = true } else if path != "<unknown>" { return true }
        }
        return !inSwift
    }

    /// The `-I` and `-fmodule-map-file` arguments of the `common-args.resp`
    /// Xcode wrote for the Clang compiles of `unit`'s own target, in this
    /// build's TARGET_TEMP_DIR and architecture, as `-Xcc` pairs in the
    /// file's order. Left out: arguments already passed, and those written in
    /// `OTHER_CFLAGS`, which Xcode gives Clang but not Swift. Empty when
    /// there is no such file, several that differ, or several targets of
    /// that module name.
    func targetHeaderArguments(for unit: String, excluding passed: [String]) -> [String] {
        let targets = context.xcodeSourceTargets?.filter { $0.module == unit && $0.isTest != true } ?? []
        guard targets.count == 1, let target = targets.first else { return [] }
        let objects = URL(fileURLWithPath: target.directory)
            .appendingPathComponent("Objects-normal/\(context.targetTriple.prefix { $0 != "-" })")
        return Self.headerArguments(in: objects, otherCFlags: target.otherCFlags ?? [], excluding: passed)
    }

    static func headerArguments(in objects: URL, otherCFlags: [String], excluding passed: [String]) -> [String] {
        let files = ((try? FileManager.default.contentsOfDirectory(at: objects, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasSuffix("-common-args.resp") }
        // Xcode writes one file per language (C, Objective-C, Objective-C++);
        // they differ in flags such as -fobjc-arc, not in these.
        let lists = Set(files.compactMap { (try? String(contentsOf: $0, encoding: .utf8)).map { headerFlags(responseFileArguments($0)) } })
        guard lists.count == 1, let found = lists.first else { return [] }
        var excluded = Set(headerFlags(otherCFlags) + headerFlags(passed.filter { $0 != "-Xcc" }))
        var flags: [String] = []
        for flag in found where excluded.insert(flag).inserted {
            flags += ["-Xcc", flag]
        }
        return flags
    }

    /// `-I<dir>`, `-I <dir>` and `-fmodule-map-file=<map>` with absolute
    /// paths, each as one argument. Everything else is dropped.
    static func headerFlags(_ arguments: [String]) -> [String] {
        var flags: [String] = []
        var index = 0
        while index < arguments.count {
            var flag = arguments[index]
            if flag == "-I", index + 1 < arguments.count {
                index += 1
                flag += arguments[index]
            }
            index += 1
            if flag.hasPrefix("-I/") || flag.hasPrefix("-fmodule-map-file=/") { flags.append(flag) }
        }
        return flags
    }

    /// Splits a response file as clang does (checked with `clang -### @file`):
    /// only space, tab, CR and LF separate arguments, quotes group them, and a
    /// backslash takes the next character as it is, inside quotes too.
    static func responseFileArguments(_ text: String) -> [String] {
        var arguments: [String] = []
        var current: String.UnicodeScalarView?
        var quote: Unicode.Scalar?
        var scalars = text.unicodeScalars.makeIterator()
        while let scalar = scalars.next() {
            if quote == nil, " \t\r\n".unicodeScalars.contains(scalar) {
                if let argument = current { arguments.append(String(argument)) }
                current = nil
                continue
            }
            var argument = current ?? String.UnicodeScalarView()
            if scalar == "\\" {
                if let next = scalars.next() { argument.append(next) }
            } else if scalar == quote {
                quote = nil
            } else if quote == nil, scalar == "'" || scalar == "\"" {
                quote = scalar
            } else {
                argument.append(scalar)
            }
            current = argument
        }
        if let argument = current { arguments.append(String(argument)) }
        return arguments
    }

    /// The modules named by "missing required module 'X'" and by its plural
    /// form, "missing required modules: 'X', 'Y'", in error lines only.
    static func missingRequiredModules(in output: String) -> [String] {
        var modules: [String] = []
        for message in errorMessages(in: output) {
            let list: Substring
            if message.hasPrefix("missing required module '") {
                list = message.dropFirst("missing required module ".count)
            } else if message.hasPrefix("missing required modules: ") {
                list = message.dropFirst("missing required modules: ".count)
            } else {
                continue
            }
            for name in list.split(separator: "'", omittingEmptySubsequences: false).enumerated() where name.offset % 2 == 1 {
                let module = String(name.element)
                if !module.isEmpty, !modules.contains(module) { modules.append(module) }
            }
        }
        return modules
    }

    /// The single-module form, kept for callers that need only the first.
    static func missingRequiredModule(in output: String) -> String? {
        missingRequiredModules(in: output).first
    }

    enum ModuleMapSearch: Equatable, Sendable {
        case found(URL)
        /// More than one map declares the module and nothing says which one
        /// the build used. Choosing would risk a patch reading other headers.
        case ambiguous([URL])
        case notFound
    }

    private func moduleMap(named module: String, importedBy unit: String) -> ModuleMapSearch {
        if let cached = moduleMaps.map(for: module, importedBy: unit) {
            if Self.moduleMapFile(cached, declares: module) { return .found(cached) }
            moduleMaps.remove(module, importedBy: unit)
        }
        // The configuration directory, such as `Debug-iphonesimulator`, is
        // the parent of the app target's TARGET_TEMP_DIR and is shared by
        // every target of the same build.
        let configuration = context.xcodeSourceTargets?
            .first { $0.module == context.moduleName }
            .map { URL(fileURLWithPath: $0.directory).deletingLastPathComponent().lastPathComponent }
        return Self.moduleMap(named: module, importedBy: unit, linkTarget: context.linkTarget,
                              configuration: configuration, sdkName: context.sdkName,
                              architecture: context.targetTriple.split(separator: "-").first.map(String.init),
                              localPackages: context.localPackageDirectories)
    }

    /// Where a Clang module's map can be, most authoritative first.
    ///
    /// 1. The explicit-module dependency graph Xcode wrote for the module
    ///    being patched, in the same configuration, SDK and architecture. It
    ///    names the map that compile actually used. Graphs of other targets,
    ///    configurations or slices are not looked at: they may name another
    ///    map of the same name.
    /// 2. Remote package checkouts, then the maps SwiftPM generates.
    /// 3. The sources of the local packages the project references, where a
    ///    C target can keep its own `module.modulemap`.
    ///
    /// A map counts only if it declares the module, outside comments; a file
    /// name proves nothing. The first place with any candidate decides, and
    /// two different candidates there are reported rather than guessed.
    static func moduleMap(named module: String, importedBy unit: String, linkTarget: String,
                          configuration: String?, sdkName: String, architecture: String?,
                          localPackages: [String]) -> ModuleMapSearch {
        var tiers: [[URL]] = []
        if let boundary = linkTarget.range(of: "/Build/") {
            let derivedData = URL(fileURLWithPath: String(linkTarget[..<boundary.lowerBound]))
            let intermediates = derivedData.appendingPathComponent("Build/Intermediates.noindex", isDirectory: true)
            if let configuration, let architecture {
                let recorded = dependencyGraphModuleMaps(named: module, importedBy: unit,
                                                         intermediates: intermediates,
                                                         configuration: configuration,
                                                         architecture: architecture)
                if let decided = decide(recorded) { return decided }
            }
            tiers += [
                [derivedData.appendingPathComponent("SourcePackages/checkouts", isDirectory: true)],
                [intermediates.appendingPathComponent("GeneratedModuleMaps-\(sdkName)", isDirectory: true)],
                [intermediates.appendingPathComponent("GeneratedModuleMaps", isDirectory: true)],
            ]
        }
        tiers.append(localPackages.map { URL(fileURLWithPath: $0, isDirectory: true) })

        for roots in tiers {
            var candidates: [URL] = []
            for root in roots {
                guard let files = FileManager.default.enumerator(
                    at: root, includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
                for case let url as URL in files
                where url.pathExtension == "modulemap" && moduleMapFile(url, declares: module) {
                    candidates.append(URL(fileURLWithPath: XcodeProject.lexicallyNormalized(url.path)))
                }
            }
            if let decided = decide(candidates) { return decided }
        }
        return .notFound
    }

    private static func decide(_ candidates: [URL]) -> ModuleMapSearch? {
        var distinct: [URL] = []
        for url in candidates where !distinct.contains(url) { distinct.append(url) }
        switch distinct.count {
        case 0: return nil
        case 1: return .found(distinct[0])
        default: return .ambiguous(distinct.sorted { $0.path < $1.path })
        }
    }

    /// Reads `<Intermediates>/<Project>.build/<configuration>/<Target>.build/
    /// Objects-normal/<architecture>/<unit>-dependencies-<n>.json`, which an
    /// explicit module build writes for every Swift target, and returns each
    /// `clangModuleMapPath` recorded for the module that still exists and
    /// declares it.
    static func dependencyGraphModuleMaps(named module: String, importedBy unit: String,
                                          intermediates: URL, configuration: String,
                                          architecture: String) -> [URL] {
        struct Entry: Decodable {
            let moduleName: String?
            let clangModuleMapPath: String?
        }
        let manager = FileManager.default
        func children(_ url: URL) -> [URL] {
            (try? manager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil,
                                              options: [.skipsHiddenFiles])) ?? []
        }

        var maps: [URL] = []
        let prefix = "\(unit)-dependencies-"
        for project in children(intermediates) where project.pathExtension == "build" {
            let configurationDirectory = project.appendingPathComponent(configuration, isDirectory: true)
            for target in children(configurationDirectory) where target.pathExtension == "build" {
                let objects = target.appendingPathComponent("Objects-normal", isDirectory: true)
                    .appendingPathComponent(architecture, isDirectory: true)
                for file in children(objects)
                where file.pathExtension == "json" && file.lastPathComponent.hasPrefix(prefix) {
                    guard let data = try? Data(contentsOf: file),
                          let entries = try? JSONDecoder().decode([Entry].self, from: data) else { continue }
                    for entry in entries where entry.moduleName == module {
                        guard let path = entry.clangModuleMapPath, path.hasPrefix("/") else { continue }
                        let url = URL(fileURLWithPath: XcodeProject.lexicallyNormalized(path))
                        if moduleMapFile(url, declares: module) { maps.append(url) }
                    }
                }
            }
        }
        return maps
    }

    static func moduleMapFile(_ url: URL, declares module: String) -> Bool {
        guard let source = try? String(contentsOf: url, encoding: .utf8) else { return false }
        return moduleMap(source, declares: module)
    }

    /// Whether a module map declares `module` at its top level:
    /// `[explicit] [framework] module Name`, or `extern module Name "..."`.
    /// Comments are not declarations, and a submodule of another module is
    /// not the module itself.
    static func moduleMap(_ source: String, declares module: String) -> Bool {
        let tokens = moduleMapTokens(source)
        var depth = 0
        for (index, token) in tokens.enumerated() {
            switch token {
            case "{": depth += 1
            case "}": depth = max(0, depth - 1)
            case "module" where depth == 0 && index + 1 < tokens.count:
                if tokens[index + 1] == module { return true }
            default: break
            }
        }
        return false
    }

    /// Splits a module map into words, braces and brackets, dropping `//` and
    /// `/* */` comments and keeping string literals whole.
    private static func moduleMapTokens(_ source: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        let scalars = Array(source.unicodeScalars)
        var index = 0
        func flush() {
            if !current.isEmpty { tokens.append(current); current = "" }
        }
        while index < scalars.count {
            let scalar = scalars[index]
            let next = index + 1 < scalars.count ? scalars[index + 1] : nil
            if scalar == "/" && next == "/" {
                flush()
                while index < scalars.count && scalars[index] != "\n" { index += 1 }
                continue
            }
            if scalar == "/" && next == "*" {
                flush()
                index += 2
                while index + 1 < scalars.count && !(scalars[index] == "*" && scalars[index + 1] == "/") {
                    index += 1
                }
                index += 2
                continue
            }
            if scalar == "\"" {
                flush()
                var literal = "\""
                index += 1
                while index < scalars.count && scalars[index] != "\"" {
                    if scalars[index] == "\\", index + 1 < scalars.count {
                        literal.unicodeScalars.append(scalars[index])
                        index += 1
                    }
                    literal.unicodeScalars.append(scalars[index])
                    index += 1
                }
                tokens.append(literal + "\"")
                index += 1
                continue
            }
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                flush()
            } else if "{}[],".unicodeScalars.contains(scalar) {
                flush()
                tokens.append(String(scalar))
            } else {
                current.unicodeScalars.append(scalar)
            }
            index += 1
        }
        flush()
        return tokens
    }

    /// Header maps in `flags` that were not written are dropped here, at
    /// compile time, so a map the build wrote after the watcher started is
    /// still used and one that is gone is not passed. Swift Build names the
    /// all-targets map `-all-non-framework-target-headers` when the target
    /// uses its product-headers VFS and `-all-target-headers` when it does
    /// not; the second stands in when only it exists.
    static func resolvingHeaderMaps(_ flags: [String],
                                    fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) })
        -> [String] {
        var result: [String] = []
        var index = 0
        while index < flags.count {
            if index + 3 < flags.count, flags[index] == "-Xcc", flags[index + 1] == "-iquote",
               flags[index + 2] == "-Xcc", flags[index + 3].hasSuffix(".hmap") {
                if fileExists(flags[index + 3]) { result += flags[index...(index + 3)] }
                index += 4
                continue
            }
            if index + 1 < flags.count, flags[index] == "-Xcc", flags[index + 1].hasPrefix("-I"),
               flags[index + 1].hasSuffix(".hmap") {
                let path = String(flags[index + 1].dropFirst(2))
                let allTargets = "-all-non-framework-target-headers.hmap"
                if fileExists(path) {
                    result += ["-Xcc", "-I" + path]
                } else if path.hasSuffix(allTargets) {
                    let fallback = String(path.dropLast(allTargets.count)) + "-all-target-headers.hmap"
                    if fileExists(fallback) { result += ["-Xcc", "-I" + fallback] }
                }
                index += 2
                continue
            }
            result.append(flags[index])
            index += 1
        }
        return result
    }

    private var common: [String] {
        var arguments = [
            "-Onone",
            "-target", context.targetTriple,
            "-sdk", context.sdkPath,
        ]
        for path in context.moduleSearchPaths { arguments += ["-I", path] }
        for path in context.frameworkSearchPaths { arguments += ["-F", path] }
        return arguments
    }

    private func frontendArguments(sources: [URL], object: URL?, name: String,
                                   flags: [String]) -> [String] {
        let wholeModule = sources.count > 1 ? ["-whole-module-optimization"] : []
        let action = object.map { ["-c", "-o", $0.path] } ?? ["-typecheck"]
        return common + wholeModule + ["-parse-as-library"] + action + ["-module-name", name]
            + Self.resolvingHeaderMaps(flags) + sources.map(\.path)
    }

    package enum ImportCheck {
        case passed
        case unchecked(String)
        case failed(String)
    }

    package func checkImport(_ resolution: ModuleResolver.Resolution, resolver: inout ModuleResolver) -> ImportCheck {
        let module = resolution.module
        switch resolver.compilerSettings(for: resolution) {
        case .unknown(let reason):
            return .unchecked(reason)
        case .flags(let flags):
            do {
                try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
                let source = workDirectory.appendingPathComponent("Probe.swift")
                try "@testable import \(module)\n".write(to: source, atomically: true, encoding: .utf8)
                // A self-import would succeed with only a warning.
                let name = module == "EmberImportCheck" ? "EmberImportCheck_" : "EmberImportCheck"
                try compile(frontendArguments(sources: [source], object: nil, name: name, flags: flags),
                            module: module, subject: module)
                return .passed
            } catch let error as EmberError {
                return .failed(error.reason)
            } catch {
                return .failed(String(describing: error))
            }
        }
    }

    private func linkArguments(objects: [URL], image: URL, name: String) -> [String] {
        var arguments = common + [
            "-Xclang-linker", "-isysroot", "-Xclang-linker", context.sdkPath,
            "-emit-library", "-o", image.path, "-module-name", name,
        ]
        arguments += objects.map(\.path)
        // Linking against the running binary resolves the replacement keys now
        // rather than at dlopen, so an ineligible declaration fails here with
        // "Undefined symbols" instead of inside the app.
        let target = context.linkTarget
        if target.hasSuffix(".dylib") {
            // An Xcode 16 debug dylib: a plain linker input, since
            // -bundle_loader only accepts an executable.
            arguments += ["-Xlinker", target]
        } else {
            arguments += ["-Xlinker", "-bundle",
                          "-Xlinker", "-bundle_loader", "-Xlinker", target]
        }
        return arguments
    }

    /// One compiler diagnostic is really a build setting, and says so nowhere.
    ///
    /// A patch reaches `private` declarations through `@_private(sourceFile:)`,
    /// which the module has to have been built for. Left untranslated, a
    /// project missing the setting is shown an error about generated source it
    /// never wrote, at a line it cannot open.
    static func explain(_ output: String) -> String? {
        guard output.contains("was not compiled for private import") else { return nil }
        return [
            "this module was not built for private imports, so the patch cannot reach its `private` declarations.",
            "",
            "Add the setting to the Debug configuration:",
            "",
            "    OTHER_SWIFT_FLAGS = $(inherited) -Xfrontend -enable-private-imports",
            "",
            "and to any local package's manifest, which Xcode does not pass OTHER_SWIFT_FLAGS into:",
            "",
            "    .unsafeFlags([\"-Xfrontend\", \"-enable-private-imports\"],",
            "                 .when(configuration: .debug))",
            "",
            "Then rebuild: the daemon reads the built binary, so the setting has no",
            "effect until the build it points at has been redone.",
        ].joined(separator: "\n")
    }

    static let issueURL = "https://github.com/yuta24/swift-ember/issues"

    /// Diagnostics that come from the module's C side rather than from the
    /// patched source.
    ///
    /// They used to be reported as "fix the source and save again", which no
    /// edit can satisfy: the generated patch only imports the module, and the
    /// header or module map it cannot find belongs to the project. Only error
    /// lines are read -- not warnings, notes, or the source lines a diagnostic
    /// quotes, which can contain any text a developer typed. Returns nil for
    /// everything else, which stays the developer's to fix.
    static func explainSetup(_ output: String, searched: [String: ModuleMapSearch] = [:]) -> String? {
        let messages = errorMessages(in: output)
        let header = messages.lazy.compactMap(missingHeader(inMessage:)).first
        let restart = "Rebuild the app, run swift-ember doctor again and restart the watcher."
        let argumentFile = """
            The -I and -fmodule-map-file arguments Xcode used are in the target's *-common-args.resp, in
            <DerivedData>/Build/Intermediates.noindex/<Project>.build/<Configuration>-<platform>/<Target>.build/Objects-normal/<arch>/
            """
        if let header {
            return """
            For '\(header)', add the search root to the target's Debug HEADER_SEARCH_PATHS.
            For example, if the file is at $(SRCROOT)/Vendor/include/\(header), use
            HEADER_SEARCH_PATHS = $(inherited) $(SRCROOT)/Vendor/include
            For <Foo/Bar.h> in Foo.framework, add the directory containing Foo.framework to FRAMEWORK_SEARCH_PATHS instead.
            For a local package, add .unsafeFlags(["-Xcc", "-I<absolute include directory>"], .when(configuration: .debug)) to the Swift target's swiftSettings in Package.swift instead.
            A Swift package's header can also need its module map: OTHER_SWIFT_FLAGS = $(inherited) -Xcc -fmodule-map-file=<map>
            \(argumentFile)
            \(restart)
            If the import still fails, report it at \(issueURL) with the header directory.
            """
        }
        if let module = messages.lazy.compactMap(missingModule(inMessage:)).first {
            return """
            For module '\(module)', add the path to its module map to the target's Debug flags. For example,
            OTHER_SWIFT_FLAGS = $(inherited) -Xcc -fmodule-map-file=<path/to/\(module).modulemap>
            For a local package, add .unsafeFlags(["-Xcc", "-fmodule-map-file=<absolute map path>"], .when(configuration: .debug)) to the Swift target's swiftSettings in Package.swift instead.
            \(argumentFile)
            \(restart)
            """
        }
        if messages.contains(where: { $0.hasPrefix("failed to import bridging header") }) {
            return """
            Check the bridging header's imports, header search paths and preprocessor definitions in Debug.
            \(restart)
            """
        }

        let modules = missingRequiredModules(in: output)
        guard !modules.isEmpty else { return nil }
        let details = modules.map { module -> String in
            switch searched[module] {
            case .found(let map):
                return "'\(module)': passing its module map (\(map.path)) did not resolve it."
            case .ambiguous(let maps):
                return "'\(module)': more than one module map declares it, and nothing recorded which one the build used:\n"
                    + maps.map { "    \($0.path)" }.joined(separator: "\n")
            case .notFound, nil:
                return "'\(module)': no module map declaring it was found in the explicit-module dependency graph of this target, in SourcePackages/checkouts, in GeneratedModuleMaps, or in the local packages the project references."
            }
        }
        let names = modules.map { "'\($0)'" }.joined(separator: ", ")
        let lines = [
            "The patch imports a module that depends on the Clang module\(modules.count == 1 ? "" : "s") \(names). Editing the source will not fix this.",
            "",
        ] + details + [
            "",
            "Please report this at \(issueURL) with the error above and the path of the module.modulemap that declares \(names).",
        ]
        return lines.joined(separator: "\n")
    }

    /// The message of every error line: `path:line:col: error: <message>`,
    /// `<unknown>:0: error: <message>`, `error: <message>`, and their `fatal
    /// error` forms. A quoted source line (`3 | ...`) and the indented
    /// markers under it are skipped even when their text looks like one.
    static func errorMessages(in output: String) -> [String] {
        output.split(whereSeparator: \.isNewline).compactMap { errorMessage($0) }
    }

    private static func errorMessage(_ line: Substring, includingNotes: Bool = false) -> String? {
        guard let first = line.first, !first.isWhitespace, first != "|" else { return nil }
        if first.isNumber, line.range(of: #"^\d+\s*\|"#, options: .regularExpression) != nil { return nil }
        for marker in ["error: ", "fatal error: "] where line.hasPrefix(marker) {
            return String(line.dropFirst(marker.count))
        }
        let markers = includingNotes ? [": error: ", ": fatal error: ", ": note: "] : [": error: ", ": fatal error: "]
        for marker in markers {
            guard let range = line.range(of: marker) else { continue }
            let location = line[..<range.lowerBound]
            guard let last = location.split(separator: ":").last, last.allSatisfy(\.isNumber) else { continue }
            return String(line[range.upperBound...])
        }
        return nil
    }

    /// The name in clang's "'Name.h' file not found", read from error lines.
    static func missingHeader(in output: String) -> String? {
        errorMessages(in: output).lazy.compactMap(missingHeader(inMessage:)).first
    }

    private static func missingModule(inMessage message: String) -> String? {
        guard message.hasPrefix("module '"), message.hasSuffix("' not found") else { return nil }
        let module = message.dropFirst("module '".count).dropLast("' not found".count)
        return module.isEmpty || module.contains("'") ? nil : String(module)
    }

    private static func missingHeader(inMessage message: String) -> String? {
        let suffix = "' file not found"
        guard message.hasPrefix("'"), message.hasSuffix(suffix), message.count > suffix.count + 1 else { return nil }
        return String(message.dropFirst().dropLast(suffix.count))
    }

    private func trim(_ output: String) -> String {
        let lines = output.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("clang: warning") }
        let start = lines.firstIndex { Self.errorMessage($0, includingNotes: true) != nil } ?? lines.startIndex
        var errors: [Substring] = []
        var context: [Substring] = []
        for line in lines[start...] {
            if Self.errorMessage(line) != nil {
                errors.append(line)
                if errors.count == 12 { break }
            } else if context.count < 12 {
                context.append(line)
            }
        }
        return (errors + context).prefix(12).joined(separator: "\n")
    }
}

/// Module maps that let a patch of one module compile, keyed by that module
/// and the Clang module it was missing.
private final class ModuleMapCache: @unchecked Sendable {
    private let lock = NSLock()
    private var maps: [String: URL] = [:]

    private func key(_ module: String, _ unit: String) -> String { unit + "\u{0}" + module }
    func map(for module: String, importedBy unit: String) -> URL? { lock.withLock { maps[key(module, unit)] } }
    func store(_ map: URL, for module: String, importedBy unit: String) {
        lock.withLock { maps[key(module, unit)] = map }
    }
    func remove(_ module: String, importedBy unit: String) { lock.withLock { maps[key(module, unit)] = nil } }
}

/// Somewhere for two concurrent readers to put what they read.
private final class Collected: @unchecked Sendable {
    private let lock = NSLock()
    private var standardOutput = Data()
    private var standardError = Data()

    func store(_ data: Data, isStandardOutput: Bool) {
        lock.withLock {
            if isStandardOutput { standardOutput = data } else { standardError = data }
        }
    }

    func text(isStandardOutput: Bool) -> String {
        lock.withLock {
            String(data: isStandardOutput ? standardOutput : standardError, encoding: .utf8) ?? ""
        }
    }
}

package enum Subprocess {
    /// At most one child per core at a time. The patch coordinator no longer
    /// runs on the cooperative pool, whose width used to bound this by
    /// accident; without a bound, tests that each build a patch started
    /// dozens of compilers at once and a three-core runner stopped making
    /// progress on anything else. A daemon compiles one patch at a time, so
    /// it never waits here.
    private static let slots = DispatchSemaphore(value: max(2, ProcessInfo.processInfo.activeProcessorCount))

    struct Result {
        let exitCode: Int32
        let combinedOutput: String
    }

    package struct SeparatedResult {
        package let exitCode: Int32
        package let standardOutput: String
        package let standardError: String
    }

    /// For callers that must not have the two streams interleaved, such as
    /// anything parsing structured output.
    package static func runSeparated(
        _ executable: String, arguments: [String],
        environment: [String: String]? = nil
    ) throws -> SeparatedResult {
        slots.wait()
        defer { slots.signal() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        // Only when the caller asks. Assigning nil here measured differently
        // from leaving it alone: a child `xcrun` then ignored the parent's
        // DEVELOPER_DIR and picked the system default Xcode, so a watcher
        // started under one Xcode resolved its compiler and settings from
        // another, and every patch failed with "module compiled with Swift
        // 6.2.3 cannot be imported by the Swift 6.4.2 compiler".
        if let environment { process.environment = environment }
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()

        // Both pipes are drained at the same time.
        //
        // Reading one to EOF and then the other is the same deadlock as waiting
        // before reading, which the comment that used to sit here was about: the
        // child fills the pipe nobody is draining, blocks, and never closes the
        // one the parent is waiting on. Measured on the exact shape this call
        // has -- a child writing to stderr and little to stdout -- 64 KB came
        // back fine and 300 KB hung forever. The caller is
        // `xcodebuild -showBuildSettings` at daemon start, so the symptom was
        // `watch` never finishing starting, with nothing printed.
        //
        // Standard error is read on a thread of its own and standard output on
        // the caller's, not both on `DispatchQueue.global()`. Callers block
        // here from Swift concurrency's cooperative pool; with every one of
        // its threads waiting on a global-queue read, the global queue had no
        // thread to run those reads on, and the whole pool stopped. Measured
        // with the daemon tests run in parallel: ten cooperative threads in
        // the wait, a child blocked writing 300 KB to stderr, and no thread
        // reading it. A `Thread` does not come from either pool.
        let collected = Collected()
        let errorRead = DispatchSemaphore(value: 0)
        let errorHandle = err.fileHandleForReading
        let reader = Thread {
            collected.store(errorHandle.readDataToEndOfFile(), isStandardOutput: false)
            errorRead.signal()
        }
        reader.name = "dev.swift-ember.subprocess-stderr"
        reader.start()
        collected.store(out.fileHandleForReading.readDataToEndOfFile(), isStandardOutput: true)
        errorRead.wait()
        process.waitUntilExit()

        return SeparatedResult(exitCode: process.terminationStatus,
                               standardOutput: collected.text(isStandardOutput: true),
                               standardError: collected.text(isStandardOutput: false))
    }

    @discardableResult
    static func run(_ executable: String, arguments: [String]) throws -> Result {
        slots.wait()
        defer { slots.signal() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Result(exitCode: process.terminationStatus,
                      combinedOutput: String(data: data, encoding: .utf8) ?? "")
    }
}
