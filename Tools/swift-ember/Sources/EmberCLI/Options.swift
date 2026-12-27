import Foundation
import EmberCore
import EmberDaemon

/// Command line parsing, kept out of `main.swift`.
///
/// Top-level code is main-actor isolated while a global function is not, so
/// parsing in place means every helper has to be annotated or every global read
/// has to be justified. A value type has neither problem.
public struct Options {
    public enum Command: String {
        case initialize = "init"
        case doctor, watch, start, stop, status, wait, xcode
    }

    public enum XcodeAction: String {
        case prepare, record, start, stop
    }

    public var command: Command
    public var xcodeAction: XcodeAction?
    public var configPath: String?
    public var ignoresProjectConfiguration = false
    public var contextPath = "ember-context.json"
    public var project: String?
    public var workspace: String?
    public var scheme: String?
    public var configuration = "Debug"
    public var derivedDataPath: String?
    public var writesInit = false
    public var emberXCConfig: String?
    public var initPostAction: XcodeAction?
    public var checksRelease = false
    public var releaseApp: String?
    public var destination: String?
    public var sourceRoots: [String] = []
    /// Nil means an emitted context keeps its own exclusions. An explicit or
    /// project-configured empty array deliberately clears them.
    public var excludedSourcePaths: [String]?
    public var sourceModules: [String: String]?
    public var device: String?
    /// Populated from Xcode's environment for Scheme actions. This is kept
    /// separate from `device`, whose presence selects the physical transport.
    public var simulator: String?
    public var signingIdentity: String?
    public var startupTimeout: TimeInterval = 60
    public var json = false
    public var waitCursor: EventCursor?
    public var waitTimeout: TimeInterval = 60
    public var rebuildCommand: String?
    public var rebuildDirectory: String?
    public var rebuildTimeout: TimeInterval = 300

    public static let usage = """
    swift-ember <command> [options]

      init      plan Debug setup for a shared Xcode scheme
      doctor    check the project, the toolchain, and the running app
      watch     watch sources and patch the running app on save
      start     run watch in the background
      stop      stop the background watcher
      status    show what the daemon would use, without starting it
      wait      wait for the background watcher's next save result
      xcode     own the watcher from Xcode Scheme actions
      skill     install, inspect, or uninstall the coding agent skill

    Machine-readable output:

      --json                         emit JSON from status, start or doctor, or NDJSON from watch

    Waiting for a save (always JSON):

      wait --after <cursor>          the cursor from start --json, status --json or the last wait
      --timeout <seconds>            give up after this long (default 60)
      exit status                    0 unchanged, reloaded or rebuilt, 2 rebuild required or failed,
                                     3 rejected, 4 timed out, 5 watcher not running

    Installing the integration:

      init --project <path> --scheme <name> [--ember-xcconfig <path>]
      --write                        apply the init plan (default: preview)
      --post-action <record|start>   choose the Build post-action (default: record)

    Checking a shipping build:

      doctor --release               check Release settings and the built app
      --configuration <name>         override Release for a custom shipping configuration
      --app <path.app>                inspect an archived or exported app
      --destination <specifier>     match the build (e.g. generic/platform=iOS)

    Xcode Scheme actions:

      xcode prepare                   snapshot Swift sources before a Debug build
      xcode record                    record source hashes after a successful Debug build
      xcode start                     record source hashes and restart the watcher
      xcode stop                      stop when the app exits

    Pointing at an Xcode project:

      --config <path.json>            defaults to the nearest .swift-ember.json
      --no-config                     do not discover a project configuration
      --project <path.xcodeproj>     or --workspace <path.xcworkspace>
      --scheme <name>                required with either
      --configuration <name>         default Debug
      --derived-data-path <dir>      match xcodebuild's -derivedDataPath
      --sources <dir>[,<dir>...]     default the project's SRCROOT
      --exclude <path>[,<path>...]   omit files or directories from change monitoring
      --device <CoreDevice-ID>       target a connected physical iOS device (or its UDID)
      --simulator <Simulator-UDID>   target a specific iOS Simulator
      --signing-identity <name|SHA>  override the patch signing identity
      --startup-timeout <seconds>    wait for background startup (default 60)
      --rebuild-command <command>    opt in to rebuilding and relaunching on Tier C changes
      --rebuild-directory <path>     working directory for the rebuild command
      --rebuild-timeout <seconds>    wait for a replacement app process (default 300)

    Pointing at a build that emits its own manifest:

      --context <path>               default ./ember-context.json

    Select the app target under "Provide build settings from" in the Scheme's
    Build pre-action (prepare) and post-action (record or start). Terminal
    commands query xcodebuild. Custom builds can use prepare and record with
    --context.
    """

    public enum ParseError: Error, CustomStringConvertible {
        case help
        case version
        case usage
        case missingValue(String)
        case invalidValue(String, String)
        case unknown(String)
        case bothContainers
        case schemeRequired
        case xcodeActionRequired
        case xcodeProjectRequired
        case derivedDataRequiresProject
        case configuration(String)
        case bothTargetModes
        case conflictingDestinations
        case conflictingConfigurationFlags

        public var description: String {
            switch self {
            case .help, .usage: Options.usage
            case .version: "swift-ember \(EmberVersion.current)"
            case .missingValue(let flag): "\(flag) needs a value"
            case .invalidValue(let flag, let value): "invalid value for \(flag): \(value)"
            case .unknown(let argument): "unknown argument: \(argument)\n\n\(Options.usage)"
            case .bothContainers: "pass --project or --workspace, not both"
            case .schemeRequired: "--scheme is required with --project or --workspace"
            case .xcodeActionRequired: "xcode needs an action: prepare, record, start, or stop"
            case .xcodeProjectRequired:
                "xcode needs a project or workspace from options, .swift-ember.json, or Xcode; prepare and record also accept --context for custom builds"
            case .derivedDataRequiresProject:
                "--derived-data-path requires an Xcode project or workspace and cannot be used with --context"
            case .configuration(let reason): reason
            case .bothTargetModes:
                "pass --context or --project/--workspace, not both"
            case .conflictingDestinations:
                "pass --device or --simulator, not both"
            case .conflictingConfigurationFlags:
                "pass --config or --no-config, not both"
            }
        }
    }

    struct ExplicitOptions {
        var context = false
        var container = false
        var scheme = false
        var configuration = false
        var sources = false
        var excludes = false
        var device = false
        var simulator = false
        var startupTimeout = false
        var rebuildCommand = false
        var rebuildDirectory = false
        var rebuildTimeout = false
        var wait = false
    }

    public static func parse(
        _ arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        currentDirectory: URL = URL(
            fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    ) throws -> Options {
        var command: Command?
        var options = Options(command: .status)
        var explicit = ExplicitOptions()
        var explicitConfigurationFile = false
        var index = 0

        func value(after flag: String) throws -> String {
            index += 1
            guard index < arguments.count else { throw ParseError.missingValue(flag) }
            return arguments[index]
        }

        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--config":
                options.configPath = try value(after: argument)
                explicitConfigurationFile = true
            case "--no-config": options.ignoresProjectConfiguration = true
            case "--json": options.json = true
            case "--after":
                let value = try value(after: argument)
                guard let cursor = EventCursor(value) else { throw ParseError.invalidValue(argument, value) }
                options.waitCursor = cursor
                explicit.wait = true
            case "--timeout":
                let value = try value(after: argument)
                guard let seconds = TimeInterval(value), seconds.isFinite, seconds > 0 else {
                    throw ParseError.invalidValue(argument, value)
                }
                options.waitTimeout = seconds
                explicit.wait = true
            case "--context":
                options.contextPath = try value(after: argument)
                explicit.context = true
            case "--project":
                options.project = try value(after: argument)
                explicit.container = true
            case "--workspace":
                options.workspace = try value(after: argument)
                explicit.container = true
            case "--scheme":
                options.scheme = try value(after: argument)
                explicit.scheme = true
            case "--configuration":
                options.configuration = try value(after: argument)
                explicit.configuration = true
            case "--write": options.writesInit = true
            case "--ember-xcconfig": options.emberXCConfig = try value(after: argument)
            case "--post-action":
                let action = try value(after: argument)
                guard let parsed = XcodeAction(rawValue: action), parsed == .record || parsed == .start else {
                    throw ParseError.invalidValue(argument, action)
                }
                options.initPostAction = parsed
            case "--release": options.checksRelease = true
            case "--app": options.releaseApp = try value(after: argument)
            case "--destination": options.destination = try value(after: argument)
            case "--derived-data-path":
                let path = try value(after: argument)
                guard !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ParseError.invalidValue(argument, path)
                }
                options.derivedDataPath = URL(
                    fileURLWithPath: path, relativeTo: currentDirectory).standardizedFileURL.path
            case "--sources":
                options.sourceRoots = try value(after: argument)
                    .split(separator: ",")
                    .map { String($0).trimmingCharacters(in: .whitespaces) }
                explicit.sources = true
            case "--exclude":
                options.excludedSourcePaths = try value(after: argument)
                    .split(separator: ",")
                    .map { String($0).trimmingCharacters(in: .whitespaces) }
                explicit.excludes = true
            case "--device":
                options.device = try value(after: argument)
                explicit.device = true
            case "--simulator":
                options.simulator = try value(after: argument)
                explicit.simulator = true
            case "--signing-identity": options.signingIdentity = try value(after: argument)
            case "--startup-timeout":
                let value = try value(after: argument)
                guard let seconds = TimeInterval(value), seconds.isFinite, seconds > 0 else {
                    throw ParseError.invalidValue(argument, value)
                }
                options.startupTimeout = seconds
                explicit.startupTimeout = true
            case "--rebuild-command":
                let command = try value(after: argument)
                guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ParseError.invalidValue(argument, command)
                }
                options.rebuildCommand = command
                explicit.rebuildCommand = true
            case "--rebuild-directory":
                let path = try value(after: argument)
                guard !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ParseError.invalidValue(argument, path)
                }
                options.rebuildDirectory = URL(
                    fileURLWithPath: path, relativeTo: currentDirectory).standardizedFileURL.path
                explicit.rebuildDirectory = true
            case "--rebuild-timeout":
                let value = try value(after: argument)
                guard let seconds = TimeInterval(value), seconds.isFinite, seconds > 0 else {
                    throw ParseError.invalidValue(argument, value)
                }
                options.rebuildTimeout = seconds
                explicit.rebuildTimeout = true
            case "-h", "--help":
                throw ParseError.help
            case "-V", "--version":
                throw ParseError.version
            default:
                guard command == nil, let parsed = Command(rawValue: argument) else {
                    throw ParseError.unknown(argument)
                }
                command = parsed
                if parsed == .xcode {
                    index += 1
                    guard index < arguments.count,
                          let action = XcodeAction(rawValue: arguments[index]) else {
                        throw ParseError.xcodeActionRequired
                    }
                    options.xcodeAction = action
                }
            }
            index += 1
        }

        if options.json, command.map({ ![.status, .start, .watch, .doctor, .wait].contains($0) }) ?? true {
            throw ParseError.configuration("--json requires status, start, watch, doctor or wait")
        }
        if explicit.wait && command != .wait {
            throw ParseError.configuration("--after and --timeout require wait")
        }
        if options.json && options.checksRelease {
            throw ParseError.configuration("--json is not available with doctor --release")
        }
        guard let command else { throw ParseError.usage }
        options.command = command

        if explicit.context && explicit.container { throw ParseError.bothTargetModes }
        if explicitConfigurationFile && options.ignoresProjectConfiguration {
            throw ParseError.conflictingConfigurationFlags
        }
        if command != .initialize, options.writesInit || options.emberXCConfig != nil || options.initPostAction != nil {
            throw ParseError.configuration("--write, --ember-xcconfig and --post-action require init")
        }
        if options.checksRelease && command != .doctor {
            throw ParseError.configuration("--release requires doctor")
        }
        if !options.checksRelease, options.releaseApp != nil || options.destination != nil {
            throw ParseError.configuration("--app and --destination require doctor --release")
        }
        if options.checksRelease && !explicit.configuration {
            options.configuration = "Release"
            explicit.configuration = true
        }

        // A complete command-line target is self-contained and must remain a
        // recovery path when a nearby configuration is malformed. An explicit
        // --config is still read because the caller asked for that file.
        let hasCompleteExplicitTarget = explicit.context
            || (explicit.container && explicit.scheme)

        do {
            if !options.ignoresProjectConfiguration, explicitConfigurationFile || !hasCompleteExplicitTarget {
                var validate: ((URL) throws -> InitPaths.Entry)?
                if command == .initialize {
                    let containerRoot = (options.project ?? options.workspace).map {
                        URL(fileURLWithPath: $0, isDirectory: true, relativeTo: currentDirectory)
                            .standardizedFileURL.deletingLastPathComponent()
                    }
                    validate = { candidate in
                        // When the manifest supplies the target, its own directory
                        // bounds this initial read. Init then checks the target root.
                        let paths = try InitPaths(root: containerRoot ?? candidate.deletingLastPathComponent())
                        return try paths.validate(candidate)
                    }
                }
                if let (configuration, url) = try ProjectConfiguration.discover(
                    explicitPath: options.configPath, environment: environment,
                    currentDirectory: currentDirectory, validating: validate
                ) {
                    options.configPath = url.path
                    try configuration.applying(to: &options, from: url, explicit: explicit)
                }
            }
        } catch {
            throw ParseError.configuration("\(error)")
        }

        if command == .xcode && !explicit.context {
            if !explicit.container, options.project == nil, options.workspace == nil {
                if let workspace = environment["WORKSPACE_PATH"], !workspace.isEmpty {
                    options.workspace = workspace
                } else if let project = environment["PROJECT_FILE_PATH"], !project.isEmpty {
                    options.project = project
                }
            }
            if !explicit.device, !explicit.simulator,
               options.device == nil, options.simulator == nil,
               let platform = environment["PLATFORM_NAME"],
               let rawIdentifier = environment["TARGET_DEVICE_IDENTIFIER"] {
                let identifier = rawIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
                let normalised = identifier.lowercased()
                // Physical CoreDevice UDIDs are not necessarily RFC UUIDs;
                // current devices commonly use `00008120-<hex>`. Simulator
                // identifiers are UUIDs today, but both are opaque here. Reject
                // only Xcode's generic destinations rather than imposing a
                // format on either kind of real destination.
                if !identifier.isEmpty,
                   !normalised.contains("placeholder"),
                   !normalised.hasPrefix("generic/") {
                    if platform == "iphoneos" {
                        options.device = identifier
                    } else if platform == "iphonesimulator" {
                        options.simulator = identifier
                    }
                }
            }
        }

        if options.device != nil && options.simulator != nil {
            throw ParseError.conflictingDestinations
        }
        if options.rebuildCommand != nil && options.rebuildDirectory == nil {
            options.rebuildDirectory = currentDirectory.standardizedFileURL.path
        }
        if options.project != nil && options.workspace != nil { throw ParseError.bothContainers }
        if (options.project != nil || options.workspace != nil) && options.scheme == nil {
            throw ParseError.schemeRequired
        }
        if command == .initialize || options.checksRelease {
            guard !explicit.context, options.project != nil || options.workspace != nil else {
                throw ParseError.configuration("pass --project or --workspace with --scheme, or use .swift-ember.json")
            }
        }
        if options.destination != nil && (options.device != nil || options.simulator != nil) {
            throw ParseError.configuration("pass --destination or --device/--simulator, not both")
        }
        if options.derivedDataPath != nil,
           explicit.context || (options.project == nil && options.workspace == nil) {
            throw ParseError.derivedDataRequiresProject
        }
        if command == .xcode && options.project == nil && options.workspace == nil {
            let recordsSources = options.xcodeAction == .prepare || options.xcodeAction == .record
            guard explicit.context && recordsSources else { throw ParseError.xcodeProjectRequired }
        }
        return options
    }

    public func appliesToXcodeConfiguration(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard let current = environment["CONFIGURATION"], !current.isEmpty else { return true }
        return current == configuration
    }

    /// Resolves the Xcode project, if one was named.
    public func resolveProject(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> XcodeProject.Resolved? {
        let container: XcodeProject.Container
        if let project { container = .project(project) }
        else if let workspace { container = .workspace(workspace) }
        else { return nil }

        let isXcodeBuildAction = command == .xcode && xcodeAction != .stop
        let hasXcodeEnvironment = ["XCODE_VERSION_ACTUAL", "PROJECT_FILE_PATH", "WORKSPACE_PATH",
                                   "CONFIGURATION", "BUILT_PRODUCTS_DIR"]
            .contains { environment[$0]?.isEmpty == false }
        let schemeSettings = isXcodeBuildAction && hasXcodeEnvironment ? environment : nil
        return try XcodeProject(container: container, scheme: scheme!,
                                configuration: configuration,
                                destination: destination ?? "generic/platform=iOS Simulator",
                                deviceIdentifier: device,
                                simulatorIdentifier: simulator,
                                derivedDataPath: derivedDataPath)
            .resolve(sourceRoots: sourceRoots,
                     excludedSourcePaths: excludedSourcePaths ?? [],
                     schemeBuildSettings: schemeSettings,
                     allowsMissingSchemeBinary: xcodeAction == .prepare)
    }

    /// The project when there is one, the manifest otherwise.
    public func buildContext(project: XcodeProject.Resolved?) throws -> BuildContext {
        if let project {
            var context = project.context
            if let excludedSourcePaths { context.excludedSourcePaths = excludedSourcePaths }
            if let sourceModules { context.sourceModules = sourceModules }
            if let signingIdentity { context.codeSigningIdentity = signingIdentity }
            return context
        }

        let url = URL(fileURLWithPath: contextPath)
        do {
            var context = try BuildContext.load(from: url)
            if let excludedSourcePaths { context.excludedSourcePaths = excludedSourcePaths }
            if let sourceModules { context.sourceModules = sourceModules }
            if let device {
                context.deviceIdentifier = device
                context.simulatorIdentifier = nil
            }
            if let simulator {
                context.deviceIdentifier = nil
                context.simulatorIdentifier = simulator
            }
            if let signingIdentity { context.codeSigningIdentity = signingIdentity }
            return context
        } catch {
            throw EmberError(stage: .watch, subject: url.lastPathComponent, reason: """
                no project and no build context.

                Either point at an Xcode project:

                    swift-ember \(command.rawValue) --project App.xcodeproj --scheme App

                or run a build that emits a manifest at \(url.path). For the
                sample app, run examples/CounterApp/build.sh.
                """, recovery: .rebuild)
        }
    }
}
