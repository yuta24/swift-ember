import Foundation

/// The subset of DESIGN.md section 6.1 that M2 actually needs, plus the
/// identity fields section 6.3 validates before a patch is applied.
///
/// M2 reads this from a manifest the application's build emits. Recovering it
/// from an Xcode build instead is section 6.2's problem; the shape here is
/// meant to survive that change.
public struct BuildContext: Codable, Sendable {
    public var moduleName: String
    public var swiftCompilerPath: String
    public var swiftCompilerVersion: String
    public var targetTriple: String
    public var sdkPath: String
    public var sdkName: String
    public var appBinaryPath: String
    public var moduleSearchPaths: [String]
    public var frameworkSearchPaths: [String] = []
    public var extraCompilerFlags: [String]
    public var sourceRoots: [String]
    /// Files or directories omitted from change monitoring and watched-module
    /// discovery. Paths are stored in the context so a detached background
    /// watcher uses the same scope as the command that created it. Sources may
    /// still be read once at startup for cross-file safety validation.
    public var excludedSourcePaths: [String] = []
    /// Xcode build outputs are also skipped when capturing safety baselines.
    public var buildOutputPaths: [String] = []
    /// Explicit source file or directory paths keyed by path, with the Swift
    /// module name as the value. These take precedence over build metadata.
    public var sourceModules: [String: String] = [:]

    public struct XcodeSourceTarget: Codable, Sendable {
        public let directory: String
        public let productName: String?
        public let module: String?
        public let compilerFlags: [String]?
        public let isTest: Bool?
        /// The target's `OTHER_CFLAGS`, which its Clang compiles read and its
        /// Swift compile does not.
        public let otherCFlags: [String]?

        public init(directory: String, productName: String? = nil, module: String? = nil,
                    compilerFlags: [String]? = nil, isTest: Bool? = nil, otherCFlags: [String]? = nil) {
            self.directory = directory
            self.productName = productName
            self.module = module
            self.compilerFlags = compilerFlags
            self.isTest = isTest
            self.otherCFlags = otherCFlags
        }
    }

    /// Nil for custom build manifests. An empty Xcode list means ownership
    /// could not be established and must not default to the app target.
    public var xcodeSourceTargets: [XcodeSourceTarget]?

    public struct XcodeProjectSources: Codable, Sendable {
        public struct Directory: Codable, Sendable {
            public let path: String
            public let excludedPaths: [String]

            public init(path: String, excludedPaths: [String]) {
                self.path = path
                self.excludedPaths = excludedPaths
            }
        }

        public var files: [String] = []
        public var directories: [Directory] = []

        public init() {}
    }

    /// Source membership Xcode declares in its project, including test targets
    /// that have never been built and have no SwiftFileList.
    public var xcodeTestSources: XcodeProjectSources?
    public var xcodeNonTestSources: XcodeProjectSources?

    /// Directories of the local Swift packages the Xcode project references.
    /// A C target in one of them can ship its own `module.modulemap`, which
    /// lives in the package's sources rather than anywhere in DerivedData, and
    /// a patch that imports a module depending on it needs that map.
    public var localPackageDirectories: [String] = []

    public var unwatchedSourcePaths: [String] { excludedSourcePaths + buildOutputPaths }

    /// Bundle identifier of the running application, used to find its data
    /// container on the selected simulator or physical device.
    public var bundleIdentifier: String

    /// A CoreDevice identifier selects the file-based physical-device
    /// transport. Nil preserves the simulator socket transport.
    public var deviceIdentifier: String?

    /// The simulator selected by Xcode. This keeps the socket transport while
    /// making container discovery deterministic when more than one simulator
    /// is booted. Nil preserves the `booted` fallback for manual invocations
    /// that do not run inside an Xcode Scheme action.
    public var simulatorIdentifier: String?

    /// Identity passed to codesign for patches loaded on a physical device.
    /// The bridge verifies the resulting TeamIdentifier against the app before
    /// it transfers the image.
    public var codeSigningIdentity: String?

    public init(moduleName: String, swiftCompilerPath: String, swiftCompilerVersion: String,
                targetTriple: String, sdkPath: String, sdkName: String, appBinaryPath: String,
                moduleSearchPaths: [String], extraCompilerFlags: [String],
                sourceRoots: [String], bundleIdentifier: String,
                debugDylibPath: String? = nil, frameworkSearchPaths: [String] = [],
                deviceIdentifier: String? = nil, simulatorIdentifier: String? = nil,
                codeSigningIdentity: String? = nil, excludedSourcePaths: [String] = [],
                buildOutputPaths: [String] = [], sourceModules: [String: String] = [:],
                xcodeSourceTargets: [XcodeSourceTarget]? = nil) {
        self.debugDylibPath = debugDylibPath
        self.frameworkSearchPaths = frameworkSearchPaths
        self.moduleName = moduleName
        self.swiftCompilerPath = swiftCompilerPath
        self.swiftCompilerVersion = swiftCompilerVersion
        self.targetTriple = targetTriple
        self.sdkPath = sdkPath
        self.sdkName = sdkName
        self.appBinaryPath = appBinaryPath
        self.moduleSearchPaths = moduleSearchPaths
        self.extraCompilerFlags = extraCompilerFlags
        self.sourceRoots = sourceRoots
        self.excludedSourcePaths = excludedSourcePaths
        self.buildOutputPaths = buildOutputPaths
        self.sourceModules = sourceModules
        self.xcodeSourceTargets = xcodeSourceTargets
        self.bundleIdentifier = bundleIdentifier
        self.deviceIdentifier = deviceIdentifier
        self.simulatorIdentifier = simulatorIdentifier
        self.codeSigningIdentity = codeSigningIdentity
    }

    /// What a patch must link against, when that is not the executable.
    ///
    /// Xcode 16 and later build Debug configurations as a thin launcher plus a
    /// `.debug.dylib` holding the actual code. The replacement keys live in the
    /// dylib; the executable has none at all, so linking a patch against it
    /// resolves nothing and `doctor` reports a correctly configured project as
    /// having no keys.
    ///
    /// Set from the build's own `ENABLE_DEBUG_DYLIB`, never inferred from the
    /// file being there. A dylib left behind by an earlier build is still on
    /// disk after the setting is turned off, and preferring it would be worse
    /// than useless: the patch would link against a binary the process is not
    /// running, and `dlopen` would resolve its load command by bringing a
    /// second copy of the whole app module into the live process. Replacements
    /// would bind into the copy, the running code would be untouched, and the
    /// tool would report success.
    public var debugDylibPath: String?

    /// The binary a patch links against.
    public var linkTarget: String { debugDylibPath ?? appBinaryPath }

    /// The fields section 6.3 requires to match between the running binary and
    /// a patch. Compared as one opaque string so a mismatch is one message
    /// rather than a field-by-field audit.
    public var identity: String {
        [moduleName, targetTriple, sdkName, swiftCompilerVersion].joined(separator: "|")
    }

    /// Tolerant of fields it does not know and of ones it has gained.
    ///
    /// The manifest is written by someone else's build script, so adding a
    /// property must not invalidate every file already on disk. Adding
    /// `frameworkSearchPaths` as a plain stored property did exactly that: the
    /// synthesized decoder demanded the key, every existing manifest failed to
    /// load, and the error said "no project and no build context" -- which
    /// points at the wrong thing entirely.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func required(_ key: CodingKeys) throws -> String {
            try container.decode(String.self, forKey: key)
        }
        moduleName = try required(.moduleName)
        swiftCompilerPath = try required(.swiftCompilerPath)
        swiftCompilerVersion = try required(.swiftCompilerVersion)
        targetTriple = try required(.targetTriple)
        sdkPath = try required(.sdkPath)
        sdkName = try required(.sdkName)
        appBinaryPath = try required(.appBinaryPath)
        bundleIdentifier = try required(.bundleIdentifier)
        // Required. A manifest without these decodes into a daemon that either
        // cannot find the app's module or watches nothing at all, and says so
        // only much later, if ever. Only fields added after the format was in
        // use get to be absent.
        moduleSearchPaths = try container.decode([String].self, forKey: .moduleSearchPaths)
        sourceRoots = try container.decode([String].self, forKey: .sourceRoots)
        extraCompilerFlags = try container.decode([String].self, forKey: .extraCompilerFlags)
        // Added later; absent in manifests written before it existed.
        frameworkSearchPaths = try container.decodeIfPresent([String].self, forKey: .frameworkSearchPaths) ?? []
        excludedSourcePaths = try container.decodeIfPresent([String].self, forKey: .excludedSourcePaths) ?? []
        buildOutputPaths = try container.decodeIfPresent([String].self, forKey: .buildOutputPaths) ?? []
        sourceModules = try container.decodeIfPresent([String: String].self, forKey: .sourceModules) ?? [:]
        xcodeSourceTargets = try container.decodeIfPresent([XcodeSourceTarget].self, forKey: .xcodeSourceTargets)
        xcodeTestSources = try container.decodeIfPresent(XcodeProjectSources.self, forKey: .xcodeTestSources)
        xcodeNonTestSources = try container.decodeIfPresent(XcodeProjectSources.self, forKey: .xcodeNonTestSources)
        localPackageDirectories = try container.decodeIfPresent([String].self, forKey: .localPackageDirectories) ?? []
        debugDylibPath = try container.decodeIfPresent(String.self, forKey: .debugDylibPath)
        deviceIdentifier = try container.decodeIfPresent(String.self, forKey: .deviceIdentifier)
        simulatorIdentifier = try container.decodeIfPresent(String.self, forKey: .simulatorIdentifier)
        codeSigningIdentity = try container.decodeIfPresent(String.self, forKey: .codeSigningIdentity)
    }

    public static func load(from url: URL) throws -> BuildContext {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(BuildContext.self, from: data)
    }

    public func write(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url)
    }
}
