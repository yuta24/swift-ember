import Foundation
import Testing
import EmberCore
@testable import EmberDaemon

// MARK: - Retrying with the target's own common-args.resp

private func scratch(_ name: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("ember-\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    guard let real = realpath(url.path, nil) else { return url }
    defer { free(real) }
    return URL(fileURLWithPath: String(cString: real), isDirectory: true)
}

/// A stand-in compiler and the build directories around it. Each rule says:
/// unless the arguments contain `needle`, print `failure` and exit 1.
/// Links always pass. Every compile's arguments are logged.
private struct Fixture {
    let root: URL
    let target: URL
    let log: URL
    var context: BuildContext

    init(_ name: String, rules: [(needle: String, failure: String)], otherCFlags: [String] = []) throws {
        root = try scratch(name)
        target = root.appendingPathComponent("DD/Build/Intermediates.noindex/App.build/Debug-iphonesimulator/App.build")
        log = root.appendingPathComponent("calls.txt")
        var script = "#!/bin/sh\ncase \"$*\" in *-emit-library*) exit 0 ;; esac\nprintf '%s\\n' \"$*\" >> '\(log.path)'\n"
        for (offset, rule) in rules.enumerated() {
            let failure = root.appendingPathComponent("failure-\(offset).txt")
            try (rule.failure + "\n").write(to: failure, atomically: true, encoding: .utf8)
            script += "case \"$*\" in *'\(rule.needle)'*) ;; *) cat '\(failure.path)' >&2; exit 1 ;; esac\n"
        }
        script += "exit 0\n"
        let compiler = root.appendingPathComponent("swiftc")
        try script.write(to: compiler, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: compiler.path)
        context = BuildContext(
            moduleName: "App", swiftCompilerPath: compiler.path, swiftCompilerVersion: "test",
            targetTriple: "arm64-apple-ios16.0-simulator", sdkPath: "/", sdkName: "iphonesimulator",
            appBinaryPath: root.appendingPathComponent("DD/Build/Products/Debug-iphonesimulator/App.app/App").path,
            moduleSearchPaths: [], extraCompilerFlags: ["-Xcc", "-I/already/passed"], sourceRoots: [],
            bundleIdentifier: "dev.ember.tests")
        context.xcodeSourceTargets = [.init(directory: target.path, module: "App", otherCFlags: otherCFlags)]
    }

    /// Writes an argument file into `Objects-normal/<arch>` of `directory`.
    func argumentFile(_ text: String, arch: String = "arm64", name: String = "0123abcd",
                      in directory: URL? = nil) throws {
        let objects = (directory ?? target).appendingPathComponent("Objects-normal/\(arch)")
        try FileManager.default.createDirectory(at: objects, withIntermediateDirectories: true)
        try text.write(to: objects.appendingPathComponent("\(name)-common-args.resp"), atomically: true, encoding: .utf8)
    }

    func compile() throws -> (error: EmberError?, compiles: [String]) {
        let compiler = PatchCompiler(context: context, workDirectory: root.appendingPathComponent("work"))
        var failure: EmberError?
        do {
            _ = try compiler.compile(source: "let x = 1\n", generation: 1, timeline: StageTimeline(generation: 1))
        } catch let error as EmberError {
            failure = error
        }
        let calls = (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
        return (failure, calls)
    }
}

private let missingHeader = "/P/Bridge.h:1:9: fatal error: 'Pkg.h' file not found"
private let packageArguments = """
    -fmodules '-fmodules-cache-path=/DD/ModuleCache.noindex' '-DDEBUG=1' -iquote /DD/App-project-headers.hmap \
    -I/already/passed -ivfsoverlay /DD/all-product-headers.yaml '-I/P/Packages/Kit/public headers' \
    -I /P/Split/include -F/DD/Products -I/DD/Products/include \
    '-fmodule-map-file=/DD/GeneratedModuleMaps-iphonesimulator/Kit.modulemap' -I/P/Packages/Kit/public\\ headers
    """

@Suite struct TargetHeaderArgumentsTests {
    @Test func argumentFilesAreSplitLikeClangSplitsThem() {
        #expect(PatchCompiler.responseFileArguments(packageArguments) == [
            "-fmodules", "-fmodules-cache-path=/DD/ModuleCache.noindex", "-DDEBUG=1",
            "-iquote", "/DD/App-project-headers.hmap", "-I/already/passed",
            "-ivfsoverlay", "/DD/all-product-headers.yaml", "-I/P/Packages/Kit/public headers",
            "-I", "/P/Split/include", "-F/DD/Products", "-I/DD/Products/include",
            "-fmodule-map-file=/DD/GeneratedModuleMaps-iphonesimulator/Kit.modulemap",
            "-I/P/Packages/Kit/public headers",
        ])
        #expect(PatchCompiler.responseFileArguments(#"'a b' "c \"d\"" e\ f '' g"#) == ["a b", #"c "d""#, "e f", "", "g"])
    }

    /// What `xcrun clang -### @file` made of the same text with Xcode 27.3:
    /// a backslash escapes inside single and double quotes alike, and only
    /// space, tab, CR and LF separate.
    @Test func argumentFilesFollowWhatClangMeasured() {
        #expect(PatchCompiler.responseFileArguments(#"'-I/s/a\b' "-I/d/a\b" "-I/d/q\"x" "-I/d/bb\\y" -I/u/c\\d"#)
                == ["-I/s/ab", "-I/d/ab", #"-I/d/q"x"#, #"-I/d/bb\y"#, #"-I/u/c\d"#])
        #expect(PatchCompiler.responseFileArguments("-I/cr/a\r\n-I/cr/b\r\n") == ["-I/cr/a", "-I/cr/b"])
        #expect(PatchCompiler.responseFileArguments("-I/fw/a\u{3000}b -I/fw/c") == ["-I/fw/a\u{3000}b", "-I/fw/c"])
        #expect(PatchCompiler.responseFileArguments("-I/t/a\t-I/t/b\u{0B}-I/t/c\u{0C}-I/t/d")
                == ["-I/t/a", "-I/t/b\u{0B}-I/t/c\u{0C}-I/t/d"])
    }

    /// Already passed in any shape, including `-Xcc -I -Xcc <path>`.
    @Test func argumentsAlreadyPassedMatchInEveryShape() throws {
        let fixture = try Fixture("passed-shapes", rules: [])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try fixture.argumentFile("-I/A -I /B -I/C '-fmodule-map-file=/M.modulemap'")
        let flags = PatchCompiler.headerArguments(
            in: fixture.target.appendingPathComponent("Objects-normal/arm64"), otherCFlags: [],
            excluding: ["-Xcc", "-I", "-Xcc", "/A", "-Xcc", "-I/B", "-Xcc", "-fmodule-map-file=/M.modulemap"])
        #expect(flags == ["-Xcc", "-I/C"])
    }

    @Test(arguments: [
        ("<unknown>:0: error: module map file '/DD/Kit.modulemap' not found", true),
        ("error: unable to load standard library", true),
        ("clang: error: no such file or directory: '/DD/x.h'", true),
        ("/P/a:b/Kit.h:1:2: error: unknown type name 'kit_t'", true),
        ("/P/a:b/Patch_001.swift:3:4: error: cannot find 'x' in scope", false),
        ("/P/Patch_001.swift:3:4: error: cannot find 'x' in scope\nerror: emit-module command failed with exit code 1", false),
        ("/P/Patch_001.swift:3:4: error: cannot find 'x' in scope\n<unknown>:0: error: failed to emit module", false),
    ])
    func clangSideFailuresAreToldFromSourceErrors(output: String, clang: Bool) {
        #expect(PatchCompiler.failsOnClangSide(output) == clang)
    }

    /// Two targets of the patched module's name: neither is guessed.
    @Test func severalTargetsOfTheModuleMeanNoRetry() throws {
        var fixture = try Fixture("two-targets", rules: [("-I/P/Packages/Kit/public headers", missingHeader)])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try fixture.argumentFile(packageArguments)
        let other = fixture.root.appendingPathComponent("DD/Build/Intermediates.noindex/Other.build/Debug-iphonesimulator/App.build")
        try fixture.argumentFile(packageArguments, in: other)
        fixture.context.xcodeSourceTargets?.append(.init(directory: other.path, module: "App"))
        #expect(try fixture.compile().compiles.count == 1)
        // A test target of the same name does not count.
        fixture.context.xcodeSourceTargets?.removeLast()
        fixture.context.xcodeSourceTargets?.append(.init(directory: other.path, module: "App", isTest: true))
        try FileManager.default.removeItem(at: fixture.log)
        #expect(try fixture.compile().compiles.count == 2)
    }

    /// Only `-I` and `-fmodule-map-file`, in the file's order, once each, and
    /// not those already passed or written in OTHER_CFLAGS.
    @Test func onlyNewIncludeAndModuleMapArgumentsAreTaken() throws {
        let fixture = try Fixture("header-arguments", rules: [])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try fixture.argumentFile(packageArguments + " -I/Clang/only '-fmodule-map-file=/Clang/Twin.modulemap' -I/Clang/split")
        let objects = fixture.target.appendingPathComponent("Objects-normal/arm64")
        let flags = PatchCompiler.headerArguments(
            in: objects, otherCFlags: ["-I/Clang/only", "-fmodule-map-file=/Clang/Twin.modulemap", "-I", "/Clang/split", "-DX"],
            excluding: ["-I", "/swift/search", "-Xcc", "-I/already/passed"])
        #expect(flags == [
            "-Xcc", "-I/P/Packages/Kit/public headers",
            "-Xcc", "-I/P/Split/include",
            "-Xcc", "-I/DD/Products/include",
            "-Xcc", "-fmodule-map-file=/DD/GeneratedModuleMaps-iphonesimulator/Kit.modulemap",
        ])
    }

    @Test func aMissingHeaderIsRetriedOnceWithTheTargetsArguments() throws {
        let fixture = try Fixture("retry", rules: [("-I/P/Packages/Kit/public headers", missingHeader)])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try fixture.argumentFile(packageArguments)
        let (error, compiles) = try fixture.compile()
        #expect(error == nil)
        #expect(compiles.count == 2)
        #expect(!compiles[0].contains("Kit.modulemap"))
        #expect(compiles[1].hasSuffix("-Xcc -I/P/Packages/Kit/public headers -Xcc -I/P/Split/include -Xcc -I/DD/Products/include -Xcc -fmodule-map-file=/DD/GeneratedModuleMaps-iphonesimulator/Kit.modulemap"))

        // Nothing is remembered: the next compile starts from the same arguments.
        try FileManager.default.removeItem(at: fixture.log)
        let (again, next) = try fixture.compile()
        #expect(again == nil)
        #expect(next.count == 2)
        #expect(next[0] == compiles[0])
    }

    @Test func aModuleNotFoundIsRetriedToo() throws {
        let fixture = try Fixture("retry-module", rules: [("Kit.modulemap", "/P/AppModel.h:3:9: fatal error: module 'Kit' not found")])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try fixture.argumentFile(packageArguments)
        let (error, compiles) = try fixture.compile()
        #expect(error == nil)
        #expect(compiles.count == 2)
    }

    @Test func aRetryThatStillMissesAHeaderReportsTheFirstFailure() throws {
        let fixture = try Fixture("retry-fails", rules: [
            ("-I/P/Packages/Kit/public headers", missingHeader),
            ("never passed", "/P/Other.h:2:10: fatal error: 'Other.h' file not found"),
        ])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try fixture.argumentFile(packageArguments)
        let (error, compiles) = try fixture.compile()
        #expect(compiles.count == 2)
        let reason = try #require(error).reason
        #expect(reason.hasPrefix(missingHeader))
        #expect(!reason.contains("Other.h"))
        #expect(reason.contains("common-args.resp"))
        #expect(error?.recovery == .configure)
    }

    /// swiftc can follow a source error with a bare `error:` line of its own.
    @Test func aSourceErrorWithABareErrorLineIsStillTheSources() throws {
        let fixture = try Fixture("retry-source-bare", rules: [
            ("-I/P/Packages/Kit/public headers", missingHeader),
            ("never passed", "/tmp/Patch_001.swift:1:9: error: cannot find 'y' in scope\nerror: emit-module command failed with exit code 1"),
        ])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try fixture.argumentFile(packageArguments)
        let (error, compiles) = try fixture.compile()
        #expect(compiles.count == 2)
        #expect(error?.reason.hasPrefix("/tmp/Patch_001.swift:1:9: error: cannot find 'y' in scope") == true)
        #expect(error?.recovery == .editAndRetry)
    }

    @Test func aSourceErrorLeftAfterTheRetryIsReported() throws {
        let sourceError = "/tmp/Patch_001.swift:1:9: error: cannot find 'y' in scope"
        let fixture = try Fixture("retry-source", rules: [
            ("-I/P/Packages/Kit/public headers", missingHeader), ("never passed", sourceError),
        ])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try fixture.argumentFile(packageArguments)
        let (error, compiles) = try fixture.compile()
        #expect(compiles.count == 2)
        #expect(error?.reason == "/tmp/Patch_001.swift:1:9: error: cannot find 'y' in scope")
        #expect(error?.recovery == .editAndRetry)
    }

    /// With no file for this build to read, or two that disagree, nothing is
    /// retried: one compile, and the advice says where the file would be.
    @Test(arguments: ["none", "differing", "otherArch", "otherConfiguration", "otherTarget"])
    func noArgumentFileOfThisBuildMeansNoRetry(_ layout: String) throws {
        let fixture = try Fixture("no-retry-\(layout)", rules: [("-I/P/Packages/Kit/public headers", missingHeader)])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let configurations = fixture.target.deletingLastPathComponent().deletingLastPathComponent()
        switch layout {
        case "differing":
            try fixture.argumentFile(packageArguments, name: "aaaa")
            try fixture.argumentFile(packageArguments + " -I/P/More", name: "bbbb")
        case "otherArch":
            try fixture.argumentFile(packageArguments, arch: "x86_64")
        case "otherConfiguration":
            try fixture.argumentFile(packageArguments, in: configurations.appendingPathComponent("Release-iphonesimulator/App.build"))
        case "otherTarget":
            try fixture.argumentFile(packageArguments, in: configurations.appendingPathComponent("Debug-iphonesimulator/Other.build"))
        default:
            break
        }
        let (error, compiles) = try fixture.compile()
        #expect(compiles.count == 1)
        let reason = try #require(error).reason
        #expect(reason.hasPrefix(missingHeader))
        #expect(reason.contains("-Xcc -fmodule-map-file=<map>"))
        #expect(reason.contains("<DerivedData>/Build/Intermediates.noindex/<Project>.build/<Configuration>-<platform>/<Target>.build/Objects-normal/<arch>/"))
    }

    /// Xcode writes one file per language; they differ in other flags only.
    @Test func filesOfEachLanguageWithTheSameHeaderArgumentsAreOneCandidate() throws {
        let fixture = try Fixture("languages", rules: [("-I/P/Packages/Kit/public headers", missingHeader)])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try fixture.argumentFile("-fobjc-arc " + packageArguments, name: "objc")
        try fixture.argumentFile(packageArguments + " -std=gnu11", name: "c")
        try fixture.argumentFile("-fno-cxx-modules " + packageArguments, name: "objcxx")
        let (error, compiles) = try fixture.compile()
        #expect(error == nil)
        #expect(compiles.count == 2)
    }

    /// The same arguments in another order would search in another order.
    @Test func headerArgumentsInAnotherOrderAreNotOneCandidate() throws {
        let fixture = try Fixture("order", rules: [("-I/P/Packages/Kit/public headers", missingHeader)])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try fixture.argumentFile("-I/A -I/B", name: "c")
        try fixture.argumentFile("-I/B -I/A", name: "objc")
        let (_, compiles) = try fixture.compile()
        #expect(compiles.count == 1)
    }

    /// A C-side failure after the retry can come from the added arguments, so
    /// it is not reported as an error in the source.
    @Test(arguments: [
        "<unknown>:0: error: redefinition of module 'Kit'",
        "/DD/Kit.modulemap:1:8: error: redefinition of module 'Kit'",
        "error: could not build module 'Kit'",
        "/tmp/Patch_001.swift:3:18: error: could not build Objective-C module 'Kit'",
        "/tmp/Patch_001.swift:3:18: error: failed to import bridging header '/P/Bridge.h'",
        "/P/Packages/Kit/public headers/Kit.h:4:2: error: \"KIT_FLAVOR is not defined\"",
        "<unknown>:0: error: module map file '/DD/Kit.modulemap' not found",
        "error: unable to load standard library",
        "clang: error: no such file or directory: '/DD/Kit.h'",
    ])
    func aClangFailureLeftAfterTheRetryReportsTheFirstFailure(_ second: String) throws {
        let fixture = try Fixture("retry-clang", rules: [
            ("-I/P/Packages/Kit/public headers", missingHeader), ("never passed", second),
        ])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try fixture.argumentFile(packageArguments)
        let (error, compiles) = try fixture.compile()
        #expect(compiles.count == 2)
        let reason = try #require(error).reason
        #expect(reason.hasPrefix(missingHeader))
        #expect(!reason.contains(second))
        #expect(reason.contains("common-args.resp"))
        #expect(error?.recovery == .configure)
    }

    @Test func identicalArgumentFilesAreOneCandidate() throws {
        let fixture = try Fixture("identical", rules: [("-I/P/Packages/Kit/public headers", missingHeader)])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try fixture.argumentFile(packageArguments, name: "aaaa")
        try fixture.argumentFile(packageArguments, name: "bbbb")
        let (error, compiles) = try fixture.compile()
        #expect(error == nil)
        #expect(compiles.count == 2)
    }

    /// Arguments the build gave only Clang, through OTHER_CFLAGS, stay out.
    @Test func otherCFlagsAreNotRetriedWith() throws {
        let fixture = try Fixture("other-cflags", rules: [("-I/P/Packages/Kit/public headers", missingHeader)],
                                  otherCFlags: ["-fmodule-map-file=/DD/GeneratedModuleMaps-iphonesimulator/Kit.modulemap"])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try fixture.argumentFile(packageArguments)
        let (error, compiles) = try fixture.compile()
        #expect(error == nil)
        #expect(compiles.count == 2)
        #expect(!compiles[1].contains("Kit.modulemap"))
    }

    /// Other compile failures are not retried.
    @Test func otherFailuresAreNotRetried() throws {
        let fixture = try Fixture("not-retried", rules: [
            ("never passed", "/P/Bridge.h:4:2: error: \"FLAVOR is not defined\""),
        ])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try fixture.argumentFile(packageArguments)
        let (_, compiles) = try fixture.compile()
        #expect(compiles.count == 1)
    }

    /// A module map found for "missing required module" and the target's
    /// arguments both stay in the compile that succeeds.
    @Test func aMissingRequiredModuleAndAMissingHeaderAreBothRecovered() throws {
        var fixture = try Fixture("both", rules: [])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let package = fixture.root.appendingPathComponent("Packages/CBase/include")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        let map = package.appendingPathComponent("module.modulemap")
        try "module CBase { header \"CBase.h\" }\n".write(to: map, atomically: true, encoding: .utf8)
        fixture.context.localPackageDirectories = [fixture.root.appendingPathComponent("Packages").path]
        try """
            #!/bin/sh
            case "$*" in *-emit-library*) exit 0 ;; esac
            printf '%s\\n' "$*" >> '\(fixture.log.path)'
            case "$*" in *'-fmodule-map-file=\(map.path)'*) ;; *) echo "error: missing required module 'CBase'" >&2; exit 1 ;; esac
            case "$*" in *'-I/P/Packages/Kit/public headers'*) ;; *) echo "\(missingHeader)" >&2; exit 1 ;; esac
            exit 0
            """.write(to: URL(fileURLWithPath: fixture.context.swiftCompilerPath), atomically: true, encoding: .utf8)
        try fixture.argumentFile(packageArguments)
        let (error, compiles) = try fixture.compile()
        #expect(error == nil)
        #expect(compiles.count == 3)
        #expect(compiles[2].contains("-fmodule-map-file=\(map.path)"))
        #expect(compiles[2].contains("-I/P/Packages/Kit/public headers"))
    }
}
