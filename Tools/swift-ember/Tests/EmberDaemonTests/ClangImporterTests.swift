import Foundation
import Testing
import EmberCore
@testable import EmberDaemon

// A patch imports the module it replaces into, and that import reads the
// module's bridging header and C modules through the patch's own Clang
// importer. These pin what reaches it from an Xcode target, and what happens
// when it still cannot read them.

private func temporaryDirectory(_ name: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("ember-\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    // /var is a link to /private/var, and directory walks report the latter.
    // `resolvingSymlinksInPath` strips /private again, so ask realpath.
    guard let real = realpath(url.path, nil) else { return url }
    defer { free(real) }
    return URL(fileURLWithPath: String(cString: real), isDirectory: true)
}

/// The `-Xcc` pairs of a flag list, in order.
private func clangArguments(_ flags: [String]) -> [String] {
    var result: [String] = []
    var index = flags.startIndex
    while index < flags.endIndex {
        if flags[index] == "-Xcc", index + 1 < flags.endIndex {
            result.append(flags[index + 1])
            index += 2
        } else {
            index += 1
        }
    }
    return result
}

// MARK: - Settings to -Xcc

/// The values are the ones Xcode 27.2 resolved for these settings in a real
/// project, and the expected arguments are the ones it passed to swiftc for
/// them. A definition that comes out with a different value compiles without
/// complaint, so every value is compared whole.
@Test func preprocessorDefinitionsKeepTheirValuesExactly() {
    let settings = [
        "GCC_PREPROCESSOR_DEFINITIONS": #"DEBUG=1  PROBE_FLAVOR=2 'GREETING=\"hi there\"' SPACED=a\ b"#
            + #" "QUOTED=1 2" EMPTY= 'NAME=O\'Brien'"#,
    ]
    #expect(XcodeProject.clangImporterFlags(from: settings) == [
        "-Xcc", "-DDEBUG=1",
        "-Xcc", "-DPROBE_FLAVOR=2",
        "-Xcc", #"-DGREETING="hi there""#,
        "-Xcc", "-DSPACED=a b",
        "-Xcc", "-DQUOTED=1 2",
        "-Xcc", "-DEMPTY=",
        "-Xcc", "-DNAME=O'Brien",
    ])
}

@Test func headerSearchPathsBecomeClangIncludePaths() throws {
    let root = try temporaryDirectory("headers")
    defer { try? FileManager.default.removeItem(at: root) }
    let deep = root.appendingPathComponent("Vendor/deep", isDirectory: true)
    try FileManager.default.createDirectory(at: deep.appendingPathComponent("a/b"), withIntermediateDirectories: true)

    let settings = [
        "HEADER_SEARCH_PATHS": "/Products/include  \"/Vendor/with space\" \"\(deep.path)\"/** /Escaped\\ Path",
    ]
    #expect(clangArguments(XcodeProject.clangImporterFlags(from: settings)) == [
        "-I/Products/include",
        "-I/Vendor/with space",
        "-I" + deep.path,
        "-I" + deep.appendingPathComponent("a").path,
        "-I" + deep.appendingPathComponent("a/b").path,
        "-I/Escaped Path",
    ])
}

/// Xcode passes user header paths quote-only, unless the project still sets
/// the legacy `ALWAYS_SEARCH_USER_PATHS`, when they become -I. Both were read
/// from Xcode 27.2's own swiftc invocation.
@Test func userHeaderSearchPathsFollowAlwaysSearchUserPaths() {
    var settings = ["USER_HEADER_SEARCH_PATHS": "\"/Vendor/user headers\" /Other"]
    #expect(XcodeProject.clangImporterFlags(from: settings) == [
        "-Xcc", "-iquote", "-Xcc", "/Vendor/user headers",
        "-Xcc", "-iquote", "-Xcc", "/Other",
    ])

    settings["ALWAYS_SEARCH_USER_PATHS"] = "YES"
    #expect(XcodeProject.clangImporterFlags(from: settings) == [
        "-Xcc", "-I/Vendor/user headers",
        "-Xcc", "-I/Other",
    ])
}

/// Xcode does not give the Swift compile OTHER_CFLAGS or the definitions
/// kept out of precompiled headers. Passing them would make a patch see a
/// definition the original code never saw.
@Test func settingsXcodeKeepsFromSwiftAreNotPassed() {
    let settings = [
        "OTHER_CFLAGS": "-DFROM_CFLAGS=3 -fno-common",
        "GCC_PREPROCESSOR_DEFINITIONS_NOT_USED_IN_PRECOMPS": "NOT_IN_PCH=1",
    ]
    #expect(XcodeProject.clangImporterFlags(from: settings) == [])
}

@Test func headerMapsArePassedInXcodesShapeAndOrder() {
    let directory = "/DD/Build/Intermediates.noindex/MixedApp.build/Debug-iphonesimulator/MixedApp.build"
    func path(_ suffix: String) -> String { "\(directory)/MixedApp-\(suffix).hmap" }
    var settings = [
        "TARGET_TEMP_DIR": directory,
        "PRODUCT_NAME": "MixedApp",
        "HEADER_SEARCH_PATHS": "/Vendor/include",
        "USER_HEADER_SEARCH_PATHS": "/User",
        "GCC_PREPROCESSOR_DEFINITIONS": "DEBUG=1",
    ]
    let maps = [
        "-Xcc", "-iquote", "-Xcc", path("generated-files"),
        "-Xcc", "-I" + path("own-target-headers"),
        "-Xcc", "-I" + path("all-non-framework-target-headers"),
        "-Xcc", "-iquote", "-Xcc", path("project-headers"),
    ]
    let rest = [
        "-Xcc", "-iquote", "-Xcc", "/User",
        "-Xcc", "-I/Vendor/include",
        "-Xcc", "-DDEBUG=1",
    ]
    #expect(XcodeProject.clangImporterFlags(from: settings) == maps + rest)

    // Swift Build: USE_HEADERMAP && !(forSwift && SWIFT_DISABLE_HEADERMAPS).
    settings["SWIFT_DISABLE_HEADERMAPS"] = "YES"
    #expect(XcodeProject.clangImporterFlags(from: settings) == rest)
    settings["SWIFT_DISABLE_HEADERMAPS"] = "NO"
    settings["USE_HEADERMAP"] = "NO"
    #expect(XcodeProject.clangImporterFlags(from: settings) == rest)
}

/// Which maps reach the compile is decided when it runs: a map written after
/// the watcher resolved its settings is used, one that is gone is not, and
/// the non-VFS all-targets map stands in for the VFS one.
@Test func headerMapsAreResolvedAtCompileTime() {
    let flags = [
        "-D", "DEBUG",
        "-Xcc", "-iquote", "-Xcc", "/T/App-generated-files.hmap",
        "-Xcc", "-I/T/App-own-target-headers.hmap",
        "-Xcc", "-I/T/App-all-non-framework-target-headers.hmap",
        "-Xcc", "-iquote", "-Xcc", "/T/App-project-headers.hmap",
        "-Xcc", "-I/Vendor/include",
    ]
    let everything = Set(["/T/App-generated-files.hmap", "/T/App-own-target-headers.hmap",
                          "/T/App-all-non-framework-target-headers.hmap", "/T/App-project-headers.hmap",
                          "/T/App-all-target-headers.hmap"])
    #expect(PatchCompiler.resolvingHeaderMaps(flags, fileExists: everything.contains) == flags)
    #expect(PatchCompiler.resolvingHeaderMaps(flags, fileExists: { _ in false })
            == ["-D", "DEBUG", "-Xcc", "-I/Vendor/include"])
    #expect(PatchCompiler.resolvingHeaderMaps(flags, fileExists: { $0 == "/T/App-all-target-headers.hmap" })
            == ["-D", "DEBUG", "-Xcc", "-I/T/App-all-target-headers.hmap", "-Xcc", "-I/Vendor/include"])
}

/// Xcode compiles Swift with the project directory as its working
/// directory, and a patch compiles elsewhere. Measured: `Sources/Legacy` in
/// HEADER_SEARCH_PATHS found the header from the project and not from the
/// worktree root.
@Test func relativeHeaderPathsAreAnchoredAtTheProjectDirectory() throws {
    let project = try temporaryDirectory("relative headers")
    defer { try? FileManager.default.removeItem(at: project) }
    let nested = project.appendingPathComponent("Vendor/deep/a", isDirectory: true)
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)

    var settings = [
        "PROJECT_DIR": project.path,
        "SRCROOT": "/Elsewhere",
        "HEADER_SEARCH_PATHS": "Sources/Legacy ../Shared \"Vendor/deep\"/** /Absolute",
        "USER_HEADER_SEARCH_PATHS": "'User Headers'",
    ]
    #expect(clangArguments(XcodeProject.clangImporterFlags(from: settings)) == [
        "-iquote", project.appendingPathComponent("User Headers").path,
        "-I" + project.appendingPathComponent("Sources/Legacy").path,
        "-I" + project.deletingLastPathComponent().appendingPathComponent("Shared").path,
        "-I" + project.appendingPathComponent("Vendor/deep").path,
        "-I" + nested.path,
        "-I/Absolute",
    ])

    // Without PROJECT_DIR, the next best is SRCROOT, then the project file.
    settings["PROJECT_DIR"] = nil
    settings["SRCROOT"] = nil
    settings["PROJECT_FILE_PATH"] = project.appendingPathComponent("App.xcodeproj").path
    #expect(clangArguments(XcodeProject.clangImporterFlags(from: settings)).contains(
        "-I" + project.appendingPathComponent("Sources/Legacy").path))
}

// MARK: - -enable-bare-slash-regex

/// Swift.xcspec in Xcode 27.2: `SWIFT_ENABLE_BARE_SLASH_REGEX` defaults to
/// YES, applies only when EFFECTIVE_SWIFT_VERSION is 4, 4.2 or 5, and passes
/// `-enable-bare-slash-regex`. Swift 6 has the syntax without it.
@Test(arguments: [
    (["EFFECTIVE_SWIFT_VERSION": "5"], true),
    (["SWIFT_VERSION": "5.0"], true),
    (["EFFECTIVE_SWIFT_VERSION": "4.2"], true),
    (["EFFECTIVE_SWIFT_VERSION": "6"], false),
    (["SWIFT_VERSION": "6.0"], false),
    (["EFFECTIVE_SWIFT_VERSION": "5", "SWIFT_ENABLE_BARE_SLASH_REGEX": "NO"], false),
    (["EFFECTIVE_SWIFT_VERSION": "5", "SWIFT_ENABLE_BARE_SLASH_REGEX": "YES"], true),
    ([:], false),
])
func bareSlashRegexFollowsXcodesCondition(settings: [String: String], expected: Bool) {
    #expect(XcodeProject.compilerFlags(from: settings).contains("-enable-bare-slash-regex") == expected)
}

@Test func bareSlashRegexIsNotRepeated() {
    let flags = XcodeProject.compilerFlags(from: [
        "EFFECTIVE_SWIFT_VERSION": "5",
        "OTHER_SWIFT_FLAGS": "-enable-bare-slash-regex",
    ])
    #expect(flags.filter { $0 == "-enable-bare-slash-regex" }.count == 1)
}

@Test func swiftFlagsComeBeforeClangFlags() {
    let flags = XcodeProject.compilerFlags(from: [
        "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "DEBUG",
        "EFFECTIVE_SWIFT_VERSION": "5",
        "GCC_PREPROCESSOR_DEFINITIONS": "DEBUG=1",
    ])
    #expect(flags == ["-D", "DEBUG", "-swift-version", "5", "-enable-bare-slash-regex", "-Xcc", "-DDEBUG=1"])
}

/// Framework targets use the same derivation.
@Test func frameworkTargetsGetTheirOwnClangFlags() {
    let app = ["TARGET_TEMP_DIR": "/Build/App.build", "PRODUCT_NAME": "App",
               "GCC_PREPROCESSOR_DEFINITIONS": "APP=1"]
    let framework = ["WRAPPER_EXTENSION": "framework", "TARGET_TEMP_DIR": "/Build/Kit.build",
                     "PRODUCT_NAME": "Kit", "HEADER_SEARCH_PATHS": "'/Kit Headers'",
                     "GCC_PREPROCESSOR_DEFINITIONS": "KIT=2"]
    let targets = XcodeProject.sourceTargets(appSettings: app, queriedTargets: [framework])
    #expect(clangArguments(targets.first { $0.module == "App" }?.compilerFlags ?? []).suffix(1) == ["-DAPP=1"])
    #expect(clangArguments(targets.first { $0.module == "Kit" }?.compilerFlags ?? []) == [
        "-iquote", "/Build/Kit.build/Kit-generated-files.hmap",
        "-I/Build/Kit.build/Kit-own-target-headers.hmap",
        "-I/Build/Kit.build/Kit-all-non-framework-target-headers.hmap",
        "-iquote", "/Build/Kit.build/Kit-project-headers.hmap",
        "-I/Kit Headers", "-DKIT=2",
    ])
}

// MARK: - Module maps

@Test func localPackagesAreReadFromTheProject() throws {
    let root = try temporaryDirectory("local-packages")
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("App/App.xcodeproj", isDirectory: true)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    try """
        // !$*UTF8*$!
        {
            objects = {
                A1 = { isa = XCLocalSwiftPackageReference; relativePath = CoreKit; };
                A2 = { isa = XCLocalSwiftPackageReference; relativePath = "../Shared Packages/Net"; };
                A3 = { isa = XCRemoteSwiftPackageReference; repositoryURL = "https://example.com/x.git"; };
            };
            rootObject = A1;
        }
        """.write(to: project.appendingPathComponent("project.pbxproj"), atomically: true, encoding: .utf8)

    let directories = XcodeProject.localPackageDirectories(in: [
        ["PROJECT_FILE_PATH": project.path], ["PROJECT_FILE_PATH": project.path],
    ])
    #expect(directories == [
        root.appendingPathComponent("Shared Packages/Net").standardizedFileURL.path,
        root.appendingPathComponent("App/CoreKit").standardizedFileURL.path,
    ])
}

private func writeModuleMap(_ url: URL, _ text: String) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try text.write(to: url, atomically: true, encoding: .utf8)
}

private func search(_ module: String, unit: String = "App", linkTarget: String,
                    configuration: String? = "Debug-iphonesimulator", architecture: String = "arm64",
                    localPackages: [String] = []) -> PatchCompiler.ModuleMapSearch {
    PatchCompiler.moduleMap(named: module, importedBy: unit, linkTarget: linkTarget,
                            configuration: configuration, sdkName: "iphonesimulator",
                            architecture: architecture, localPackages: localPackages)
}

@Test func moduleMapsComeFromThePatchedTargetsOwnDependencyGraph() throws {
    let root = try temporaryDirectory("dependency-graph")
    defer { try? FileManager.default.removeItem(at: root) }
    let derivedData = root.appendingPathComponent("DerivedData")
    let linkTarget = derivedData.appendingPathComponent("Build/Products/Debug-iphonesimulator/App.app/App.debug.dylib").path
    let intermediates = derivedData.appendingPathComponent("Build/Intermediates.noindex")

    let real = root.appendingPathComponent("Pkg/Sources/CBase/include/module.modulemap")
    try writeModuleMap(real, "module CBase {\n header \"CBase.h\"\n export *\n}\n")
    let other = root.appendingPathComponent("Other/module.modulemap")
    try writeModuleMap(other, "module CBase {}\n")

    func graph(_ relative: String, _ entries: [[String: Any]], modified: Date = Date()) throws {
        let url = intermediates.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: entries).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }
    let older = Date(timeIntervalSinceNow: -3600)
    try graph("App.build/Debug-iphonesimulator/App.build/Objects-normal/arm64/App-dependencies-1.json", [
        ["moduleName": "Swift", "modulePath": "/x/Swift.swiftmodule", "isFramework": false],
        ["moduleName": "CBase", "clangModuleMapPath": real.path, "clangModulePath": "/x/CBase.pcm"],
        ["moduleName": "Gone", "clangModuleMapPath": root.appendingPathComponent("missing.modulemap").path],
    ], modified: older)
    // Newer graphs that name another map: another slice, another
    // configuration, and another target of the same build. None of them is
    // the compile being patched, so none of them may win.
    let elsewhere: [[String: Any]] = [["moduleName": "CBase", "clangModuleMapPath": other.path]]
    try graph("App.build/Debug-iphonesimulator/App.build/Objects-normal/x86_64/App-dependencies-1.json", elsewhere)
    try graph("App.build/Release-iphonesimulator/Other.build/Objects-normal/arm64/Other-dependencies-1.json", elsewhere)
    try graph("App.build/Release-iphonesimulator/App.build/Objects-normal/arm64/App-dependencies-1.json", elsewhere)
    try graph("App.build/Debug-iphonesimulator/Other.build/Objects-normal/arm64/Other-dependencies-1.json", elsewhere)

    #expect(search("CBase", linkTarget: linkTarget) == .found(real))
    #expect(search("CBase", linkTarget: linkTarget, architecture: "x86_64") == .found(other))
    #expect(search("CBase", unit: "Other", linkTarget: linkTarget) == .found(other))
    // A recorded map that no longer exists is not used, and nothing else
    // stands in for it.
    #expect(search("Gone", linkTarget: linkTarget) == .notFound)
    #expect(search("Swift", linkTarget: linkTarget) == .notFound)
    // A recorded path whose file now declares something else is not used.
    try writeModuleMap(real, "module Replaced {}\n")
    #expect(search("CBase", linkTarget: linkTarget) == .notFound)
}

/// A local package's C target can ship its own module map in its sources.
/// Nothing in DerivedData points at it without explicit modules.
@Test func moduleMapsAreFoundInLocalPackageSources() throws {
    let root = try temporaryDirectory("local-modulemap")
    defer { try? FileManager.default.removeItem(at: root) }
    let package = root.appendingPathComponent("CoreKit")
    let wanted = package.appendingPathComponent("Sources/CBase/include/module.modulemap")
    try writeModuleMap(package.appendingPathComponent("Sources/CUnrelated/include/module.modulemap"),
                       "module CUnrelated {}\n")
    try writeModuleMap(wanted, "module CBase [system] {\n}\n")
    let linkTarget = root.appendingPathComponent("DD/Build/Products/Debug-iphonesimulator/App.app/App").path

    #expect(search("CBase", linkTarget: linkTarget, localPackages: [package.path]) == .found(wanted))
    #expect(search("CMissing", linkTarget: linkTarget, localPackages: [package.path]) == .notFound)
    #expect(search("CBase", linkTarget: linkTarget) == .notFound)

    // Two maps declaring it, and nothing to say which the build used.
    let second = package.appendingPathComponent("Sources/CBaseCopy/include/module.modulemap")
    try writeModuleMap(second, "module CBase {}\n")
    #expect(search("CBase", linkTarget: linkTarget, localPackages: [package.path]) == .ambiguous([wanted, second]))
}

/// Both reproduced in review: a file named after the module that declares
/// another, and a declaration that is only a comment.
@Test func aModuleMapMustDeclareTheModule() throws {
    let root = try temporaryDirectory("declarations")
    defer { try? FileManager.default.removeItem(at: root) }
    let package = root.appendingPathComponent("Pkg")
    try writeModuleMap(package.appendingPathComponent("a/CBase.modulemap"), "module Other {}\n")
    try writeModuleMap(package.appendingPathComponent("b/module.modulemap"), "// module CBase\nmodule Other {}\n")
    try writeModuleMap(package.appendingPathComponent("c/module.modulemap"), "/* module CBase {} */ module Other {}\n")
    try writeModuleMap(package.appendingPathComponent("d/module.modulemap"),
                       "module Parent {\n  module CBase { header \"x.h\" }\n}\n")
    let linkTarget = root.appendingPathComponent("DD/Build/Products/App.app/App").path
    #expect(search("CBase", linkTarget: linkTarget, localPackages: [package.path]) == .notFound)

    #expect(PatchCompiler.moduleMap("explicit framework module CBase {}", declares: "CBase"))
    #expect(PatchCompiler.moduleMap("extern module CBase \"other/module.modulemap\"", declares: "CBase"))
    #expect(PatchCompiler.moduleMap("module \"Quoted // not a comment\" {}\nmodule CBase {}", declares: "CBase"))
    #expect(!PatchCompiler.moduleMap("module CBaseExtra {}", declares: "CBase"))
}

@Test func localPackageDirectoriesSurviveTheContextFile() throws {
    var context = BuildContext(
        moduleName: "App", swiftCompilerPath: "/usr/bin/swiftc", swiftCompilerVersion: "test",
        targetTriple: "arm64-apple-ios16.0-simulator", sdkPath: "/", sdkName: "iphonesimulator",
        appBinaryPath: "/App", moduleSearchPaths: [], extraCompilerFlags: [],
        sourceRoots: [], bundleIdentifier: "dev.ember.tests")
    context.localPackageDirectories = ["/Packages/CoreKit"]
    let decoded = try JSONDecoder().decode(BuildContext.self, from: JSONEncoder().encode(context))
    #expect(decoded.localPackageDirectories == ["/Packages/CoreKit"])

    // A context written before the field existed still loads.
    var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(context)) as? [String: Any])
    object["localPackageDirectories"] = nil
    let old = try JSONDecoder().decode(BuildContext.self, from: JSONSerialization.data(withJSONObject: object))
    #expect(old.localPackageDirectories == [])
}

// MARK: - What the developer is told

/// The two failures the probe reproduced, verbatim apart from paths.
@Test func aBridgingHeaderFailureIsASetupProblem() throws {
    let output = """
    /Project/Sources/MixedApp-Bridging-Header.h:1:9: error: 'LegacyCounter.h' file not found
    1 | #import "LegacyCounter.h"
    /tmp/.ember/Patch_001.swift:3:18: error: failed to import bridging header '/Project/Sources/MixedApp-Bridging-Header.h'
    3 | @testable import MixedApp
    """
    let explanation = try #require(PatchCompiler.explainSetup(output))
    #expect(explanation.contains("'LegacyCounter.h'"))
    #expect(explanation.contains("HEADER_SEARCH_PATHS"))
    #expect(explanation.contains("FRAMEWORK_SEARCH_PATHS"))
    #expect(explanation.contains("-I<absolute include directory>"))
    #expect(explanation.contains(PatchCompiler.issueURL))

    // A failure inside the bridging header that is not a missing file, such
    // as an #error guarding a definition, is the same kind of problem.
    let guarded = """
    /Project/Vendor/include/ProbeConfig.h:4:2: error: "PROBE_FLAVOR is not defined"
    /tmp/.ember/Patch_001.swift:3:18: error: failed to import bridging header '/Project/Sources/App-Bridging-Header.h'
    """
    let guardedExplanation = try #require(PatchCompiler.explainSetup(guarded))
    #expect(guardedExplanation.contains("bridging header"))
}

@Test func aMissingHeaderOutsideTheBridgingHeaderIsASetupProblem() throws {
    let output = "/Packages/Kit/include/Kit.h:2:10: fatal error: 'internal/config.h' file not found"
    #expect(PatchCompiler.missingHeader(in: output) == "internal/config.h")
    #expect(try #require(PatchCompiler.explainSetup(output)).contains("'internal/config.h'"))
}

@Test func aMissingModuleIsASetupProblemWhetherOrNotAMapWasTried() throws {
    let output = "/tmp/.ember/Patch_001.swift:3:18: error: missing required module 'CBase'"
    let none = try #require(PatchCompiler.explainSetup(output))
    #expect(none.contains("'CBase'"))
    #expect(none.contains("no module map declaring it was found"))
    #expect(none.contains(PatchCompiler.issueURL))

    let map = URL(fileURLWithPath: "/Pkg/include/module.modulemap")
    let tried = try #require(PatchCompiler.explainSetup(output, searched: ["CBase": .found(map)]))
    #expect(tried.contains("/Pkg/include/module.modulemap"))
    #expect(tried.contains("did not resolve it"))

    let other = URL(fileURLWithPath: "/Other/module.modulemap")
    let ambiguous = try #require(PatchCompiler.explainSetup(output, searched: ["CBase": .ambiguous([map, other])]))
    #expect(ambiguous.contains("more than one module map"))
    #expect(ambiguous.contains("/Other/module.modulemap"))
}

/// The compiler also has a plural form.
@Test func severalMissingModulesAreAllRecovered() throws {
    let output = "<unknown>:0: error: missing required modules: 'CA', 'CB'"
    #expect(PatchCompiler.missingRequiredModules(in: output) == ["CA", "CB"])
    let explanation = try #require(PatchCompiler.explainSetup(output))
    #expect(explanation.contains("'CA', 'CB'"))
    #expect(PatchCompiler.missingRequiredModules(in: output + "\nerror: missing required module 'CC'")
            == ["CA", "CB", "CC"])
}

/// Measured in review: a patch body whose string literal looks like a
/// missing header was reported as a configuration problem. Only error lines
/// count; quoted source, markers under it, warnings and notes do not.
@Test(arguments: [
    """
    /tmp/.ember/Patch_001.swift:5:19: error: cannot convert value of type 'String' to specified type 'Int'
    5 |     let _: Int = "'Wrong.h' file not found"
      |                  `- error: cannot convert value of type 'String' to specified type 'Int'
    """,
    """
    /tmp/.ember/Patch_001.swift:5:19: error: cannot find 'x' in scope
    5 |     print("failed to import bridging header 'B.h'")
    6 |     print("x: error: missing required module 'CBase'")
    """,
    """
    /tmp/.ember/Patch_001.swift:5:19: warning: 'Old.h' file not found
    /tmp/.ember/Patch_001.swift:5:19: note: failed to import bridging header '/B.h'
    /tmp/.ember/Patch_001.swift:6:1: error: cannot find 'y' in scope
    """,
])
func sourceDisplayAndWarningsAreNotReadAsSetupProblems(output: String) {
    #expect(PatchCompiler.explainSetup(output) == nil)
    #expect(PatchCompiler.missingRequiredModules(in: output) == [])
}

@Test func errorLinesAreReadInEveryLocationForm() {
    let output = """
    /a b/Bridging-Header.h:1:9: fatal error: 'Legacy.h' file not found
    <unknown>:0: error: missing required module 'CBase'
    error: failed to import bridging header '/B.h'
    """
    #expect(PatchCompiler.errorMessages(in: output) == [
        "'Legacy.h' file not found",
        "missing required module 'CBase'",
        "failed to import bridging header '/B.h'",
    ])
}

@Test(arguments: [
    "/tmp/.ember/Patch_001.swift:5:9: error: cannot find 'x' in scope",
    "/tmp/.ember/Patch_001.swift:5:9: error: '/' is not a prefix unary operator",
    "/tmp/.ember/Patch_001.swift:3:8: error: no such module 'Missing'",
])
func sourceErrorsStayTheDevelopersToFix(output: String) {
    #expect(PatchCompiler.explainSetup(output) == nil)
}

/// End to end through `compile`, with a stand-in compiler that prints what
/// swiftc printed in the probe, so the recovery the watcher shows is pinned
/// and not only the classifier behind it.
@Test(arguments: [
    ("B.h:1:9: fatal error: 'LegacyCounter.h' file not found", EmberError.Recovery.configure,
     "HEADER_SEARCH_PATHS = $(inherited) $(SRCROOT)/Vendor/include"),
    ("Bridge.h:2:9: error: module 'CBase' not found", .configure,
     "OTHER_SWIFT_FLAGS = $(inherited) -Xcc -fmodule-map-file=<path/to/CBase.modulemap>"),
    ("error: missing required module 'CBase'", .configure, "no module map declaring it was found"),
    ("error: cannot find 'x' in scope", .editAndRetry, ""),
    ("Probe.swift:3:6: error: missing argument for parameter 'b' in call", .editAndRetry, ""),
])
func compileFailuresCarryTheRightRecovery(output: String, expected: EmberError.Recovery, hint: String) throws {
    let root = try temporaryDirectory("recovery")
    defer { try? FileManager.default.removeItem(at: root) }
    let compiler = root.appendingPathComponent("swiftc")
    let message = root.appendingPathComponent("message.txt")
    let warning = """
    Probe.swift:2:3: warning: unused value
    1 | let label = "A.swift:1:2: note: quoted text"
    2 |   42
      |   `- warning: unused value

    """
    var diagnostics = String(repeating: warning, count: 25)
    if output.contains(".h:") {
        diagnostics += "B.h:1:9: note: in file included from B.h:1:\n1 | #import \"Bridge.h\"\n"
        diagnostics += output + "\nerror: failed to import bridging header '/B.h'"
    } else if output.contains("missing argument") {
        diagnostics += """
        \(output)
        3 | g(a:1)
          |      `- error: missing argument for parameter 'b' in call
        Probe.swift:1:6: note: 'g(a:b:)' declared here
        1 | func g(a: Int, b: Int) {}
        """
    } else {
        diagnostics += output
    }
    try diagnostics.write(to: message, atomically: true, encoding: .utf8)
    try "#!/bin/sh\ncat '\(message.path)' >&2\nexit 1\n".write(to: compiler, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: compiler.path)

    let context = BuildContext(
        moduleName: "App", swiftCompilerPath: compiler.path, swiftCompilerVersion: "test",
        targetTriple: "arm64-apple-ios16.0-simulator", sdkPath: "/", sdkName: "iphonesimulator",
        appBinaryPath: root.appendingPathComponent("DD/Build/Products/App.app/App").path,
        moduleSearchPaths: [], extraCompilerFlags: [], sourceRoots: [], bundleIdentifier: "dev.ember.tests")
    let patchCompiler = PatchCompiler(context: context, workDirectory: root.appendingPathComponent("work"))
    let error = try #require(throws: EmberError.self) {
        try patchCompiler.compile(source: "let x = 1\n", generation: 1, timeline: StageTimeline(generation: 1))
    }
    #expect(error.stage == .compile)
    #expect(error.recovery == expected)
    #expect(error.reason.hasPrefix(output))
    #expect(!error.reason.contains("unused value"))
    #expect(!error.reason.contains("quoted text"))
    if output.contains(".h:") {
        #expect(error.reason.contains("note: in file included from B.h:1:"))
        #expect(error.reason.contains("1 | #import"))
    } else if output.contains("missing argument") {
        #expect(error.reason.contains("3 | g(a:1)"))
        #expect(error.reason.contains("note: 'g(a:b:)' declared here"))
    }
    #expect(error.reason.components(separatedBy: "\n\n")[0].split(separator: "\n").count <= 12)
    if hint.isEmpty {
        #expect(!error.reason.contains("\n\n"))
    } else {
        #expect(error.reason.contains(hint))
    }
}

@Test func patchImportChecksUseTheTargetsFlagsOrReportMissingSettings() throws {
    let root = try temporaryDirectory("import-check")
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("Screen.swift")
    let compiler = root.appendingPathComponent("swiftc")
    try """
    #!/bin/sh
    echo "$@" >&2
    exit 1
    """.write(to: compiler, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: compiler.path)
    var context = BuildContext(
        moduleName: "App", swiftCompilerPath: compiler.path, swiftCompilerVersion: "test",
        targetTriple: "arm64-apple-ios16.0-simulator", sdkPath: "/", sdkName: "iphonesimulator",
        appBinaryPath: "/App", moduleSearchPaths: [], extraCompilerFlags: ["-DAppOnly"],
        sourceRoots: [root.path], bundleIdentifier: "dev.ember.tests")
    context.sourceModules = [source.path: "Feature"]
    for flags in [nil, ["-DFeatureOnly"]] {
        context.xcodeSourceTargets = [.init(directory: root.path, module: "Feature", compilerFlags: flags)]
        var resolver = ModuleResolver(context: context, cacheDirectory: root)
        let resolution = try resolver.resolve(source).get()
        let probe = PatchCompiler(context: context, workDirectory: root)
        switch probe.checkImport(resolution, resolver: &resolver) {
        case .unchecked: #expect(flags == nil)
        case .failed(let reason):
            #expect(reason.contains("-typecheck"))
            #expect(reason.contains("-DFeatureOnly"))
            #expect(!reason.contains("-DAppOnly"))
            let line = try String(contentsOf: root.appendingPathComponent("Probe.swift"), encoding: .utf8)
            #expect(line == "@testable import Feature\n")
        case .passed: Issue.record("the test compiler always fails")
        }
    }
}
