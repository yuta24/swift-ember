import Foundation
import EmberCore
import EmberGen

/// Drives one save through the pipeline: classify, generate, compile, deliver,
/// load, report.
///
/// Everything policy-shaped lives here rather than in the runtime, per
/// DESIGN.md section 4.3. The runtime's only decision is whether `dlopen`
/// worked.
public actor PatchCoordinator {
    /// The actor runs on a queue of its own, not on Swift concurrency's
    /// cooperative pool. Its work waits synchronously on `swiftc`, `xcrun`
    /// and the runtime for seconds at a time, and on the pool each wait holds
    /// one of only as many threads as the machine has cores: on a three-core
    /// runner, three coordinators compiling left nothing to run the IPC
    /// server, the watcher, or anything else that was only awaiting. A serial
    /// dispatch queue keeps the actor's one-at-a-time guarantee and gets its
    /// thread from GCD, which adds threads when one blocks.
    private let queue = DispatchSerialQueue(label: "dev.swift-ember.patch-coordinator")

    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    private struct PreparedChange: Sendable {
        let url: URL
        let current: String
        let index: FileIndex
        let plan: PatchPlan
        let resolution: ModuleResolver.Resolution

        /// A carried declaration already resident in an earlier image changed.
        /// It has no replacement record of its own, but loading its new copy
        /// together with the remembered callers is observable.
        let updatesLoadedContribution: Bool

        var requiresImage: Bool {
            !plan.replacements.isEmpty || updatesLoadedContribution
        }
    }

    private struct PatchContribution: Sendable {
        let url: URL
        let index: FileIndex
        let plan: PatchPlan
    }

    private struct PreparedTarget: Sendable {
        let key: String
        let resolution: ModuleResolver.Resolution
        let changes: [PreparedChange]
        let urls: Set<URL>
        let contributions: [PatchContribution]
        let flags: [String]
    }

    private struct DeferredTarget: Sendable {
        var urls: Set<URL> = []
        var blockers: Set<URL> = []
    }

    private let context: BuildContext
    private let server: IPCServer
    private let compiler: PatchCompiler
    private let simulatorContainer: SimulatorContainer?
    private let physicalDevice: PhysicalDeviceBridge?
    private var resolver: ModuleResolver
    /// Read once per running-build epoch. A proven automatic rebuild clears
    /// the cache before the next patch inspects the replacement keys.
    private var cachedInventory: ModuleInventory?
    private var unbuiltSources: Set<URL> = []
    private var inventory: ModuleInventory {
        if let inventoryOverride { return inventoryOverride }
        if let cachedInventory { return cachedInventory }
        let inventory = ModuleInventory.read(from: context.linkTarget)
        cachedInventory = inventory
        return inventory
    }
    private let inventoryOverride: ModuleInventory?
    /// Unlike the inventory, re-read whenever the binary changes.
    ///
    /// The inventory's excuse for caching -- a rebuild means a relaunch -- is
    /// exactly what this check exists to disprove.
    private let buildUUIDReader: BuildUUID
    private let buildUUIDOverride: [String]?
    private var buildUUIDs: [String] { buildUUIDOverride ?? buildUUIDReader.current() }
    /// Set when a patch may have been partly applied and cleared only by a
    /// fresh process.
    ///
    /// DESIGN.md section 17: a load or registration failure may leave the
    /// process in an uncertain state, and the session should say "restart
    /// recommended" unless recovery is proven. Until this existed the daemon
    /// printed the failure and went on patching a process whose contents it
    /// could no longer describe -- reporting later reloads as successful on
    /// top of a state nobody could vouch for.
    private var uncertain: EmberError?
    /// The process the flag is about. Clearing needs a different one.
    private var uncertainProcess: Int32?
    private var physicalProcessId: Int32?
    /// The process that `baselines` and `memories` describe: the last one a
    /// patch was committed for, or the first to connect since the build.
    ///
    /// A relaunched app starts from the built binary with no patch in it, so
    /// when a different process of the same build connects, everything the
    /// coordinator remembers about the previous one stops being true.
    private var describedProcess: Int32?
    /// The build's text of every source a committed patch has overwritten in
    /// `baselines`, taken just before the first overwrite. Nil text means the
    /// file did not exist in the build. This is all a relaunch needs to put
    /// the baselines back, because every other file is still at its build
    /// text.
    private var buildTimeSources: [URL: BuildTimeSource] = [:]
    private struct BuildTimeSource: Sendable {
        let text: String?
    }
    /// Counts changes of the process the coordinator describes, and resets of
    /// what it knows about it. A patch whose answer arrives after either was
    /// computed for a process that is no longer the one described, so it must
    /// not be committed. Bumped on every switch to a different process, even
    /// when nothing had been applied to restore.
    private var processEpoch: UInt64 = 0
    /// The last relaunch that left sources pending, until `watch` reports it.
    private var pendingRestart: ProcessRestart?
    /// Suppresses only consecutive duplicates for one running process. A
    /// different message, or an app relaunch with a new pid, makes the same
    /// diagnostic useful again.
    private var lastRuntimeLog: (processId: Int32, log: RuntimeLogMessage)?

    private var baselines: [URL: String] = [:]
    private var baselineBuildUUIDs: Set<String>?
    /// The binary's UUIDs when the baselines were taken, verified or not.
    /// A process of another binary is not a relaunch of this build.
    private var primedBuildUUIDs: Set<String>?
    /// Build-time snapshots for sources omitted from file watching. They still
    /// participate in cross-file safety checks because their declarations are
    /// present in the running binary. Keeping their original text also avoids
    /// trusting an ignored on-disk edit that the process has not rebuilt.
    private var excludedSafetyBaselines: [URL: String] = [:]
    /// The baseline's parsed form, kept because it only changes when a patch
    /// lands. Re-parsing it on every save doubled the cost of classification,
    /// which is the one stage that grows with the size of the file being
    /// edited.
    private var baselineIndexes: [URL: FileIndex] = [:]
    /// Functions with a source-location literal in a default argument, per
    /// file, with the source they were read from. Recomputed only when that
    /// text changes; most files fail the textual prefilter and cost nothing.
    private var magicDefaultCallees: [URL: (source: String, callees: [MagicDefaultCallee])] = [:]
    /// What each file has already contributed to this session's patches.
    ///
    /// A carried declaration stays only in the patches, so every later patch
    /// for that file has to carry it again. Only a proven rebuild clears this:
    /// the new binary has absorbed the declaration and starts a fresh epoch.
    private var memories: [URL: SessionMemory] = [:]
    /// Source URLs whose on-disk contents are not represented by the running
    /// process. One target owns one conservative retry unit: later saves are
    /// re-read from disk and folded into it, so no stored source snapshot can
    /// go stale and no declaration moves between competing pending stores.
    private var deferredTargets: [String: DeferredTarget] = [:]
    /// Each reported file remembers its failed poll. Only a revert wakes
    /// still-pending siblings across targets; ordinary retries stay local.
    private var reportedUnresolved: [URL: Set<URL>] = [:]
    /// Membership failures have no target of their own. Only a failed
    /// poll's blockers can link them to a patchable source.
    private var unresolvedSources: Set<URL> = []
    private var generation: UInt64 = 0

    /// `deliver` exists so the load path can be reached without a simulator.
    ///
    /// Not gratuitous: a test for what happens *after* a load has to get past
    /// the copy into the app container, and without this every such test
    /// stopped at TRANSFER and asserted nothing while passing.
    /// `inventory`, like `deliver`, exists so the stages after it can be
    /// reached without a built application. Both default to reading the real
    /// thing.
    public init(context: BuildContext, server: IPCServer, workDirectory: URL,
                deliver: (@Sendable (URL) throws -> URL)? = nil,
                inventory: ModuleInventory? = nil,
                buildUUIDs: [String]? = nil,
                sourceResolver: ModuleResolver? = nil) {
        self.init(context: context, server: server, workDirectory: workDirectory,
                  deliver: deliver, inventory: inventory, buildUUIDs: buildUUIDs,
                  sourceResolver: sourceResolver, deviceBridge: nil)
    }

    init(context: BuildContext, server: IPCServer, workDirectory: URL,
         deliver: (@Sendable (URL) throws -> URL)? = nil,
         inventory: ModuleInventory? = nil, buildUUIDs: [String]? = nil,
         sourceResolver: ModuleResolver? = nil, deviceBridge: PhysicalDeviceBridge?) {
        self.context = context
        self.server = server
        self.compiler = PatchCompiler(context: context, workDirectory: workDirectory)
        if context.deviceIdentifier == nil {
            self.simulatorContainer = SimulatorContainer(
                bundleIdentifier: context.bundleIdentifier,
                deviceIdentifier: context.simulatorIdentifier)
            self.physicalDevice = nil
        } else {
            self.simulatorContainer = nil
            self.physicalDevice = deviceBridge ?? PhysicalDeviceBridge(context: context, workDirectory: workDirectory)
        }
        self.resolver = sourceResolver ?? ModuleResolver(
            context: context,
            cacheDirectory: workDirectory.appendingPathComponent("package-manifest-cache", isDirectory: true))
        self.deliverOverride = deliver
        self.inventoryOverride = inventory
        self.buildUUIDOverride = buildUUIDs
        self.buildUUIDReader = BuildUUID(binary: context.linkTarget)
    }

    private let deliverOverride: (@Sendable (URL) throws -> URL)?

    public struct SourcePreparation: Sendable {
        public let diagnostics: [String]
        public let testSources: Set<URL>
    }

    /// Captures the complete source tree before adopting any baseline.
    @discardableResult
    public func primeBaselines(
        from roots: [URL],
        excluding sourceFilter: SourcePathFilter = SourcePathFilter()
    ) async throws -> SourcePreparation {
        let snapshot = try await SourceSnapshot.captureForStartup(from: roots, excluding: sourceFilter)
        return primeBaselines(from: snapshot)
    }

    /// Index package membership and compiler settings before the first save.
    /// Keep unknown sources in the baseline so existing files get the right
    /// diagnostic, and drop tests even from the cross-file safety checks.
    @discardableResult
    public func primeBaselines(
        from snapshot: SourceSnapshot, buildUUIDs: [String]? = nil
    ) -> SourcePreparation {
        var tests: Set<URL> = []
        var diagnostics: [String] = []
        var targets: Set<ModuleResolver.Resolution> = []
        for url in Array(snapshot.watched.keys).sorted(by: { $0.path < $1.path }) {
            switch resolver.membership(of: url) {
            case .patchable(let target):
                if let manifest = target.manifest, targets.insert(target).inserted,
                   case .unknown(let reason) = resolver.compilerSettings(for: target) {
                    diagnostics.append("\(manifest.path): \(target.module)'s compiler settings are unavailable: \(reason)")
                }
            case .test: tests.insert(url)
            case .unresolved(let failure): diagnostics.append(failure.description)
            }
        }
        for url in snapshot.excluded.keys where resolver.isTestSource(url) { tests.insert(url) }
        baselines = snapshot.watched.filter { !tests.contains($0.key) }
        excludedSafetyBaselines = snapshot.excluded.filter { !tests.contains($0.key) }
        baselineIndexes = [:]
        magicDefaultCallees = [:]
        baselineBuildUUIDs = buildUUIDs.map { Set($0) }
        primedBuildUUIDs = baselineBuildUUIDs ?? Set(self.buildUUIDs)
        return SourcePreparation(diagnostics: diagnostics, testSources: tests)
    }

    /// Starts a new source-to-process session after an explicitly configured
    /// rebuild command has produced and launched a different process.
    @discardableResult
    public func resetAfterRebuild(to snapshot: SourceSnapshot, buildUUIDs: [String]? = nil) -> SourcePreparation {
        cachedInventory = nil
        unbuiltSources.removeAll()
        resolver.reset()
        let preparation = primeBaselines(from: snapshot, buildUUIDs: buildUUIDs)
        memories = [:]
        deferredTargets = [:]
        reportedUnresolved.removeAll()
        unresolvedSources.removeAll()
        uncertain = nil
        uncertainProcess = nil
        lastRuntimeLog = nil
        generation = 0
        // The rebuilt binary contains every source in the new baseline, so
        // nothing is left to restore when its process is later relaunched.
        buildTimeSources = [:]
        describedProcess = nil
        pendingRestart = nil
        processEpoch += 1
        simulatorContainer?.invalidate()
        return preparation
    }

    public func captureSources(
        from roots: [URL], excluding sourceFilter: SourcePathFilter, ignoring buildOutputs: SourcePathFilter
    ) throws -> SourceSnapshot {
        try SourceSnapshot.capture(from: roots, excluding: sourceFilter, ignoring: buildOutputs) {
            resolver.isTestSource($0)
        }
    }

    /// Used by the watcher to discard a removal event queued while a rebuild
    /// was running. If the rebuilt binary was produced without that file, its
    /// absence is already represented by the new baseline and must not trigger
    /// another rebuild.
    public func hasBaseline(for url: URL) -> Bool {
        baselines[url.standardizedFileURL] != nil
    }

    /// Forgets a file that was created after the running build and then
    /// removed before any patch containing it loaded. The removal itself is
    /// safe to ignore because the process never contained the file, but its
    /// pending URL must also disappear or every later edit in that target will
    /// keep trying to read a path that no longer exists.
    public func discardRemovedSourceWithoutBaseline(_ url: URL) {
        let url = url.standardizedFileURL
        guard baselines[url] == nil else { return }
        baselineIndexes.removeValue(forKey: url)
        magicDefaultCallees.removeValue(forKey: url)
        memories.removeValue(forKey: url)
        unbuiltSources.remove(url)
        unresolvedSources.remove(url)
        reportedUnresolved.removeValue(forKey: url)
        for target in Array(deferredTargets.keys) {
            guard var deferred = deferredTargets[target] else { continue }
            deferred.urls.remove(url)
            deferred.blockers.remove(url)
            if deferred.urls.isEmpty {
                deferredTargets.removeValue(forKey: target)
            } else {
                deferredTargets[target] = deferred
            }
        }
    }

    /// The process whose source baseline this coordinator currently describes.
    /// Physical devices expose it through their status file; Simulator apps
    /// expose it through the authenticated socket session.
    public func connectedProcessID() -> Int32? {
        if let physicalDevice {
            physicalProcessId = physicalDevice.connectedProcess()
            return physicalProcessId
        }
        return server.currentSession?.hello.processId
    }

    /// A rebuild must change the binary, not merely relaunch the old app.
    public func currentBuildUUIDs() -> [String] { buildUUIDs }

    /// Simulator runtimes read the expected build UUIDs when opening their
    /// socket. Reconnect after publishing a rebuilt session in case the new
    /// process launched before that publication completed.
    public func refreshRuntimeSession() {
        if physicalDevice == nil { server.disconnectCurrentSession() }
    }

    /// Returns a process only when it proves that it is running the binary
    /// currently on disk. This is the success condition for automatic rebuild
    /// recovery; a different pid alone is not enough if launch raced session
    /// publication and read the previous build UUIDs.
    public func currentBuildProcessID() -> Int32? {
        if physicalDevice != nil { return connectedProcessID() }
        guard let hello = server.currentSession?.hello,
              hello.buildIdentity == context.identity,
              hello.expectedBuildUUIDs == buildUUIDs,
              hello.buildMatchesProcess else { return nil }
        return hello.processId
    }

    /// Publishes where to reach the daemon into the app's container.
    ///
    /// Re-runs the lookup rather than trusting the cache, because the usual
    /// reason to call this again is that the app was reinstalled and now lives
    /// somewhere else. Without that, a reinstall left the session file in the
    /// old container, the app never found it, and the daemon waited for a
    /// connection that could not happen.
    public func announceSession(checkSimulatorSession: (@Sendable (URL) throws -> Void)? = nil) throws {
        if let physicalDevice {
            // A status cached from the preceding build must not survive the
            // publication of a new expected UUID set.
            physicalProcessId = nil
            try physicalDevice.writeSession(token: server.token,
                                            buildIdentity: context.identity,
                                            buildUUIDs: buildUUIDs)
            if let processId = physicalDevice.connectedProcess() {
                processDidConnect(processId)
                physicalProcessId = processId
            }
        } else if let simulatorContainer {
            simulatorContainer.invalidate()
            try simulatorContainer.writeSession(port: server.port, token: server.token,
                                                buildIdentity: context.identity, buildUUIDs: buildUUIDs,
                                                beforeWriting: checkSimulatorSession)
        }
    }

    public var hasPhysicalProcess: Bool { physicalProcessId != nil }

    /// Keeps the file-based device session reachable without copying the
    /// session file on every polling tick. A connected app only needs a cheap
    /// status heartbeat; the session is republished when that heartbeat can no
    /// longer see this watch token, which also covers an app reinstall moving
    /// its data container.
    @discardableResult
    public func maintainPhysicalSession() throws -> Bool {
        guard let physicalDevice else { return false }
        if let processId = physicalDevice.connectedProcess() {
            processDidConnect(processId)
            physicalProcessId = processId
            return true
        }

        physicalProcessId = nil
        try physicalDevice.writeSession(token: server.token,
                                        buildIdentity: context.identity,
                                        buildUUIDs: buildUUIDs)
        if let processId = physicalDevice.connectedProcess() {
            processDidConnect(processId)
            physicalProcessId = processId
            return true
        }
        return false
    }

    public enum Outcome: Sendable {
        case ignored
        /// A reported edit now matches the connected process's baseline
        /// and the watcher has no pending sources.
        case unchanged(urls: [URL])
        case rejected(EmberError)
        case applied(generation: UInt64, declarations: [String], carried: [String],
                     /// Whether the runtime could count what the image registered.
                     /// False means the reload happened and nothing confirmed it.
                     verified: Bool,
                     /// What the runtime counted, and what it should have been,
                     /// so an unverified reload can say which way the count was
                     /// wrong rather than only that it was. Nil means the
                     /// runtime could not read the image at all.
                     registered: (counted: Int, expected: Int)?,
                     /// What the runtime's UIKit adapter touched to make the
                     /// generation visible, or nil when it touched nothing.
                     refreshed: String?,
                     /// Replaced declarations that UIKit has already called and
                     /// will not call again on its own.
                     oneShot: [OneShotNote],
                     timeline: StageTimeline)
        /// Refused without being examined, because the running process can no
        /// longer be described. Carries the failure that caused it.
        case sessionUncertain(EmberError)
    }

    public var isUncertain: Bool { uncertain != nil }

    /// Mirrors a user-facing watcher result into the running application's
    /// Xcode console. This channel is deliberately best-effort: the daemon's
    /// own log remains canonical, and a display failure cannot change patch
    /// state or poison a session.
    @discardableResult
    public func reportToRuntime(_ log: RuntimeLogMessage) -> Bool {
        do {
            let processId: Int32
            if let physicalDevice {
                // Reporting must not launch a synchronous `devicectl` status
                // probe. Session maintenance and the patch path establish this
                // value; without one, the canonical host log is sufficient.
                guard let connected = physicalProcessId else { return false }
                processId = connected
                if let previous = lastRuntimeLog,
                   previous.processId == processId, previous.log == log {
                    return false
                }
                physicalDevice.sendRuntimeLog(log)
            } else {
                guard let session = server.currentSession else { return false }
                processId = session.hello.processId
                if let previous = lastRuntimeLog,
                   previous.processId == processId, previous.log == log {
                    return false
                }
                try server.send(type: "runtimeLog", payload: log)
            }
            lastRuntimeLog = (processId, log)
            return true
        } catch {
            return false
        }
    }

    /// Called when an app connects, with the pid it reported.
    ///
    /// A reconnect is not a restart. The runtime re-dials whenever its socket
    /// drops -- a suspend and resume in the simulator is enough -- and the same
    /// process coming back says nothing about the state that poisoned the
    /// session. Only a different pid is evidence of a new process, which is
    /// the one state this daemon can vouch for without having watched it
    /// become that way.
    ///
    /// The same evidence ends what the coordinator remembers about the
    /// previous process. A relaunched app starts from the built binary with
    /// no patch in it, so the baselines go back to the build and the session's
    /// contributions are forgotten; sources that still differ from the build
    /// wait for the next save, and `takeProcessRestart()` says which. The same
    /// process reconnecting changes nothing, and neither does a new one when
    /// nothing had been applied.
    public func sessionDidConnect(processId: Int32) {
        processDidConnect(processId)
    }

    /// A reconnect clears an uncertain session only when the runtime proves
    /// the current build. A different PID carrying the preceding session
    /// file's UUIDs is not recovery.
    public func sessionDidConnect(hello: Hello) {
        guard provesCurrentBuild(hello) else { return }
        processDidConnect(hello.processId)
    }

    /// The relaunch noticed since the last call, if it left sources pending,
    /// for `watch` to report once. A Simulator app is noticed on connect; a
    /// device process by the status heartbeat; either one by a save that
    /// finds a different process connected.
    public func takeProcessRestart() -> ProcessRestart? {
        defer { pendingRestart = nil }
        return pendingRestart
    }

    private func provesCurrentBuild(_ hello: Hello) -> Bool {
        hello.buildIdentity == context.identity
            && hello.expectedBuildUUIDs == buildUUIDs
            && hello.buildMatchesProcess
    }

    private func processDidConnect(_ processId: Int32) {
        if uncertain != nil, processId != uncertainProcess {
            uncertain = nil
            uncertainProcess = nil
        }
        guard let previous = describedProcess, previous != processId else {
            describedProcess = processId
            return
        }
        describedProcess = processId
        // Whatever is restored below, an answer still outstanding was computed
        // for the previous process. Counted here rather than in
        // `restoreBuildBaselines`, which returns early when no patch has been
        // committed yet: a relaunch while the first load was in flight left
        // the epoch alone, and the old process's answer was committed.
        processEpoch += 1
        // A process of another binary is not a relaunch of this build: the
        // automatic rebuild's replacement connects before `resetAfterRebuild`
        // starts its baseline, and after a manual rebuild every save is refused
        // until the watcher restarts. There is nothing to restore for either.
        if let primedBuildUUIDs, Set(buildUUIDs) != primedBuildUUIDs { return }
        restoreBuildBaselines(previous: previous, current: processId)
    }

    /// Puts the coordinator back where it was at the build, for a process
    /// that has none of this session's patches.
    ///
    /// Deliberately does not reload anything. A relaunch is not a save, and
    /// the developer may be mid-edit; sources that differ from the build are
    /// put in the deferred unit of their target, which the next save re-reads
    /// from disk and applies together with whatever it changed.
    private func restoreBuildBaselines(previous: Int32, current: Int32) {
        guard !buildTimeSources.isEmpty else { return }
        let overwritten = buildTimeSources
        buildTimeSources = [:]
        memories = [:]
        var pending: [URL] = []
        for (url, original) in overwritten.sorted(by: { $0.key.path < $1.key.path }) {
            if let text = original.text {
                baselines[url] = text
            } else {
                // Created after the build and known only from a patch. The new
                // process has never seen it, which is the state a file added
                // since the build is in before its first patch.
                baselines.removeValue(forKey: url)
            }
            baselineIndexes.removeValue(forKey: url)
            guard let source = try? String(contentsOf: url, encoding: .utf8) else { continue }
            // A connect can race a save already on disk. Keep its report
            // until the poll observes that the new process matches it.
            if source == original.text { continue }
            guard let resolution = try? resolver.resolve(url).get() else { continue }
            deferredTargets[targetKey(resolution), default: DeferredTarget()].urls.insert(url)
            pending.append(url)
        }
        guard !pending.isEmpty else { return }
        let earlier = pendingRestart?.pending ?? []
        pendingRestart = ProcessRestart(
            processId: current, previousProcessId: pendingRestart?.previousProcessId ?? previous,
            pending: Set(earlier).union(pending).sorted { $0.path < $1.path })
    }

    /// Records the failure as the reason the session can no longer be
    /// described, and returns it so the call site still throws normally.
    ///
    /// Deliberately not derived from `recovery` or from the stage. "Could not
    /// find the app container" also recommends a restart and leaves the
    /// process untouched; only the paths where a load may have half-happened
    /// come through here.
    ///
    /// `process` is the one the request was handed to, recorded before the
    /// answer was awaited. It used to be read here, after the failure, and by
    /// then it described the wrong process: a disconnect clears the session
    /// before it fails the request, so the flag recorded no process and the
    /// same pid redialling a second later cleared it; a replacement installs
    /// its own pid first, so the fresh process was the one refused.
    private func poison(_ error: EmberError, process: Int32?) -> EmberError {
        uncertain = error
        uncertainProcess = process
        // A different process may already have connected while the request
        // was outstanding, and its connect may already have been processed,
        // when there was nothing to clear. It is exactly the evidence that
        // clears the flag, so apply it now rather than wait for a reconnect
        // that will not come.
        if physicalDevice != nil {
            if let current = physicalProcessId, current != process {
                processDidConnect(current)
            }
        } else if let hello = server.currentSession?.hello, hello.processId != process,
                  provesCurrentBuild(hello) {
            processDidConnect(hello.processId)
        }
        return error
    }

    /// Whether a failure leaves a process nobody can describe.
    ///
    /// Narrower than it first was, because a review showed the old rule
    /// poisoned the everyday case of saving with no app running. The question
    /// is only ever "could this patch have taken effect", and there are two
    /// ways for the answer to be unknown: the request was sent and no answer
    /// came back, or the runtime answered at a stage where it cannot vouch for
    /// what happened.
    ///
    /// Everything the runtime does answer today means nothing took effect --
    /// a missing image was never opened, and `dlopen` unmaps an image it could
    /// not finish binding -- so those do not poison. The stages reserved for
    /// "cannot vouch" are REGISTER and VERIFY, which nothing emits yet; naming
    /// them here is what lets a future failure mode say so.
    /// UIKit entry points that have already run for every object that exists,
    /// and that nothing calls again just because a patch loaded.
    ///
    /// Replacing one is correct and invisible, which is the outcome this tool
    /// treats as worse than a refusal, so it is said out loud rather than
    /// left for the developer to discover by staring at an unchanged screen.
    /// It is a caveat and not a rejection, because the reload itself stands:
    /// any object created from now on gets the new body. There is no option
    /// that makes it visible sooner --- one was built and removed; see
    /// `Ember.RefreshOptions` --- so this note is the whole of the answer.
    ///
    /// Matched on the replacement target --- the name with its argument labels
    /// --- and only for a member of some type. A method of one's own called
    /// `viewDidLoad` earns the same note; the cost of that is a line of output,
    /// and what the line says of it is still true, since UIKit is not going to
    /// call it again either. If the developer's own code calls it, they can see
    /// that from the same screen they are reading.
    ///
    /// Every entry carries its parentheses, and that is what keeps a *property*
    /// named `viewDidLoad` out: a property's replacement target is the bare
    /// name, so it cannot match. Pinned by
    /// `everyOneShotTargetIsSpelledAsAFunction`, because the protection is in
    /// the spelling rather than in a check anybody can see. `contextPath` does
    /// the rest: a top-level function has no type for the advice to name.
    ///
    /// The scope is not decoration. A view or a scene can be made again inside
    /// the live process, which holds the patch, so the next one runs the new
    /// body. An application delegate cannot: there is one per process, and a
    /// relaunched process starts from the built binary with nothing loaded ---
    /// so for those the honest advice is the opposite one.
    static let oneShotLifecycleTargets: [String: OneShotScope] = [
        "loadView()": .instance,
        "viewDidLoad()": .instance,
        "awakeFromNib()": .instance,
        "scene(_:willConnectTo:options:)": .instance,
        "application(_:didFinishLaunchingWithOptions:)": .process,
        "applicationDidFinishLaunching(_:)": .process,
    ]

    private static func oneShotLifecycleMethods(among declarations: [PatchableDeclaration]) -> [OneShotNote] {
        declarations.compactMap { declaration in
            guard declaration.contextPath != nil,
                  let scope = oneShotLifecycleTargets[declaration.replacementTarget]
            else { return nil }
            return OneShotNote(name: declaration.displayName, scope: scope)
        }
    }

    static func cannotDescribeProcess(after error: any Error) -> Bool {
        switch error {
        case IPCServer.IPCError.timedOut, IPCServer.IPCError.disconnected:
            true            // sent; the outcome is unknown
        case IPCServer.IPCError.notConnected,
             IPCServer.IPCError.sendFailed:
            false           // never left the daemon
        case IPCServer.IPCError.versionMismatch:
            // The two sides cannot read each other, so the request was not
            // understood and nothing was applied. Saying "relaunch the app"
            // here would be both wrong and unhelpful: what is needed is a
            // matching runtime.
            false
        case let failure as EmberError:
            // The physical bridge has already classified its failures. A
            // rebuild/configuration response proves the runtime rejected the
            // request; `.restart` is reserved for a timeout or another result
            // whose effect on the process is unknown.
            failure.recovery == .restart
        default:
            true            // an unrecognised failure around the send
        }
    }

    /// Keeps the bridge's structured recovery advice intact. In particular a
    /// protocol mismatch needs a rebuild and a signing failure needs project
    /// configuration; wrapping every physical-device failure as `.restart`
    /// sent the developer toward an action that could not fix either one.
    static func loadFailure(from error: any Error, subject: String) -> EmberError {
        if let failure = error as? EmberError { return failure }
        let recovery: EmberError.Recovery
        if case IPCServer.IPCError.versionMismatch = error { recovery = .rebuild }
        else { recovery = .restart }
        return EmberError(stage: .load, subject: subject,
                           reason: "\(error)", recovery: recovery)
    }

    private static func cannotDescribeProcess(afterRuntimeStage stage: Stage) -> Bool {
        stage == .register || stage == .verify
    }

    public func handle(change url: URL) async -> Outcome {
        await handle(changes: [url])
    }

    private func relaunchedDuringLoad(_ generation: UInt64, subject: String) -> EmberError {
        EmberError(stage: .load, subject: subject,
                   reason: """
                       the app was relaunched while g\(generation) was loading. The new process \
                       starts from the build without this session's patches, so the changed \
                       sources stay pending and are applied again with the next save in their module.
                       """,
                   recovery: .editAndRetry)
    }

    private func buildChangedError() -> EmberError {
        EmberError(stage: .watch, subject: context.linkTarget,
                   reason: "the link target changed after its source baseline was verified. Restart the watcher after rebuilding.",
                   recovery: .rebuild)
    }

    private func targetKey(_ resolution: ModuleResolver.Resolution) -> String {
        resolution.module + "\u{0}" + (resolution.manifest?.standardizedFileURL.path ?? "")
    }

    /// A target stops waiting on its blockers when its last edit is
    /// back at the process baseline. Other targets keep their own blockers.
    private func discardMatchingSources(_ noChangeURLs: Set<URL>, in affectedTargets: Set<String>) {
        guard !noChangeURLs.isEmpty else { return }
        for target in affectedTargets {
            guard var deferred = deferredTargets[target] else { continue }
            deferred.urls.subtract(noChangeURLs)
            if deferred.urls.isEmpty {
                deferredTargets.removeValue(forKey: target)
            } else {
                deferredTargets[target] = deferred
            }
        }

        for url in noChangeURLs { reportedUnresolved.removeValue(forKey: url) }
    }

    /// Files already matching the process have no failed edit to undo.
    private func markReportedUnresolved(
        targets: some Sequence<String>, excluding matched: Set<URL> = []
    ) {
        var batch = Set(targets.flatMap { deferredTargets[$0]?.urls ?? [] })
        batch.subtract(matched)
        for url in batch {
            // A failed single-target retry must not forget the original poll.
            if let previous = reportedUnresolved[url], !previous.isSubset(of: batch) {
                reportedUnresolved[url] = previous.union(batch)
            } else {
                reportedUnresolved[url] = batch
            }
        }
    }

    /// Applies one complete file-watcher batch as one dynamic image.
    ///
    /// Classification and generation finish for every contributing file
    /// before anything reaches the application. Baselines and session memory
    /// advance only after that single image is confirmed loaded, so there is
    /// no state in which the process represents only a successful prefix of a
    /// multi-file save.
    public func handle(changes input: [URL], added: Set<URL> = []) async -> Outcome {
        switch await run(changes: input, added: added) {
        case .settled(let outcome):
            return outcome
        case .owing(let outcome, let targets, let excluding):
            // The one place a failed or refused poll is recorded: the
            // still-deferred URLs of the targets it involved, minus the ones
            // that already match the process. Splitting the pipeline's
            // answer this way is what keeps the recording here -- an exit
            // that owes a record cannot return without saying so, and a
            // successful path cannot record by accident.
            markReportedUnresolved(targets: targets, excluding: excluding)
            return outcome
        }
    }

    /// What one run of the pipeline ended in, and whether it still owes the
    /// developer an answer about the poll's files.
    private enum BatchOutcome: Sendable {
        /// The run reported a failure, a refusal, or a session that can no
        /// longer be described, and did not put the poll's files into the
        /// process. `handle` records the still-deferred URLs of `targets`,
        /// minus `excluding`, so a later save that puts exactly those files
        /// back answers `unchanged`.
        case owing(Outcome, targets: Set<String>, excluding: Set<URL>)
        /// Nothing is owed: the run reloaded, answered `unchanged`, said
        /// nothing, or reported a problem about the watcher rather than
        /// about this poll's files.
        case settled(Outcome)
    }

    /// The pipeline behind `handle`, driven to whichever end a poll finds.
    private func run(changes input: [URL], added: Set<URL> = []) async -> BatchOutcome {
        let inputURLs = Set(input.map(\.standardizedFileURL))
            .sorted { $0.path < $1.path }
        guard !inputURLs.isEmpty else { return .settled(.ignored) }
        if let baselineBuildUUIDs, Set(buildUUIDs) != baselineBuildUUIDs {
            // Owed to no file: the build itself changed rather than this
            // poll's sources, every later save answers the same way until
            // the watcher restarts, and a fresh watcher starts with no
            // memory of this report.
            return .owing(.rejected(buildChangedError()), targets: [], excluding: [])
        }
        // Before classifying, so a relaunch the coordinator has not heard of
        // yet is not compared against the previous process's baselines: a save
        // of the text that process already had would be dropped as no change.
        // A Simulator app's connect reaches the coordinator from a task of its
        // own and can lose that race; reading the session costs nothing. A
        // device process is read through `devicectl`, so it is checked only
        // before a patch or an unchanged answer, and by the heartbeat.
        if physicalDevice == nil, let hello = server.currentSession?.hello, provesCurrentBuild(hello) {
            processDidConnect(hello.processId)
        }

        let added = Set(added.map(\.standardizedFileURL))
        resolver.refreshPackageSources(for: added)
        var inputSet: Set<URL> = []
        var directlyTouchedTargets: Set<String> = []
        var resolutions: [URL: ModuleResolver.Resolution] = [:]
        var unresolved: [String] = []
        var unresolvedURLs: Set<URL> = []
        var requiresConfiguration = false
        for url in inputURLs {
            unresolvedSources.remove(url)
            switch resolver.membership(of: url) {
            case .patchable(let resolution):
                inputSet.insert(url)
                unbuiltSources.remove(url)
                let target = targetKey(resolution)
                resolutions[url] = resolution
                directlyTouchedTargets.insert(target)
                deferredTargets[target, default: DeferredTarget()].urls.insert(url)
            case .test:
                continue
            case .unresolved(let failure):
                inputSet.insert(url)
                if added.contains(url) { unbuiltSources.insert(url) }
                if failure.hasNoOwner && unbuiltSources.contains(url) {
                    unresolved.append(failure.rebuildDescription)
                } else {
                    requiresConfiguration = true
                    unresolved.append(failure.description)
                }
                unresolvedURLs.insert(url)
                unresolvedSources.insert(url)
            }
        }
        guard !inputSet.isEmpty else { return .settled(.ignored) }

        // A safe event for a blocker also wakes the target that was waiting on
        // it, even though that URL belongs to another compiler context.
        var affectedTargets = directlyTouchedTargets
        for (target, deferred) in deferredTargets
            where !deferred.blockers.isDisjoint(with: inputSet) {
            affectedTargets.insert(target)
        }
        // Declared before any exit, so every report below can exclude the
        // files classification finds already matching the process.
        var noChangeURLs: Set<URL> = []
        var subject = "\(inputURLs.count) source files"
        let urls = Array(affectedTargets.flatMap {
            deferredTargets[$0]?.urls ?? []
        }).sorted { $0.path < $1.path }

        let next = generation + 1
        let timeline = StageTimeline(generation: next)
        var currentIndexes: [URL: FileIndex] = [:]
        var currentChanges: [PreparedChange] = []
        var refusal: EmberError?
        var refusedURLs: Set<URL> = []
        var safelyObservedURLs: Set<URL> = []

        // One classification timing for the atomic unit. Indexing is the bulk
        // of this stage, and splitting it into one row per file would make the
        // generation summary stop adding up to the batch the user saved.
        timeline.measure(.classify) {
            for url in urls {
                let baseline = baselines[url] ?? ""
                guard let current = try? String(contentsOf: url, encoding: .utf8) else {
                    refusedURLs.insert(url)
                    if refusal == nil {
                        refusal = EmberError(
                            stage: .watch, subject: url.lastPathComponent,
                            reason: "the changed source could not be read, so the complete save batch is unavailable",
                            recovery: .editAndRetry)
                    }
                    continue
                }
                let currentIndex = DeclarationIndexer.index(source: current)
                let baselineIndex = baselineIndexes[url]
                    ?? DeclarationIndexer.index(source: baseline)
                baselineIndexes[url] = baselineIndex
                currentIndexes[url] = currentIndex
                let memory = memories[url] ?? SessionMemory()

                switch ChangeClassifier.classifyForBatch(
                    before: baselineIndex, after: currentIndex,
                    memory: memory) {
                case .noChange:
                    noChangeURLs.insert(url)
                    safelyObservedURLs.insert(url)
                    continue
                case .rebuildRequired(let reason):
                    refusedURLs.insert(url)
                    if refusal == nil {
                        // Only when the refusal shown is the SwiftUI one: a
                        // stored property added alongside still needs its own
                        // rebuild, and a diff beside it would read as the fix.
                        let bodies = SwiftUIOptInSuggestion.refusedBodies(
                            before: baselineIndex, after: currentIndex)
                        let suggestion = bodies.contains { reason.hasPrefix($0 + ": ") }
                            ? SwiftUIOptInSuggestion.make(
                                source: current, path: url.path, identities: bodies)
                            : nil
                        refusal = EmberError(stage: .classify, subject: url.lastPathComponent,
                                             reason: reason, recovery: .rebuild,
                                             suggestion: suggestion)
                    }
                case .hotPatch(let plan):
                    guard let resolution = resolutions[url] ?? (try? resolver.resolve(url).get()),
                          affectedTargets.contains(targetKey(resolution)) else {
                        refusedURLs.insert(url)
                        if refusal == nil {
                            refusal = EmberError(
                                stage: .classify, subject: url.path,
                                reason: "source module membership changed during this watch session. Restart watch after rebuilding.",
                                recovery: .configure)
                        }
                        continue
                    }
                    let updatesLoadedContribution = memory.carried.contains { identity in
                        baselineIndex.patchable[identity]?.body
                            != currentIndex.patchable[identity]?.body
                    }
                    let change = PreparedChange(
                        url: url, current: current, index: currentIndex, plan: plan,
                        resolution: resolution,
                        updatesLoadedContribution: updatesLoadedContribution)
                    currentChanges.append(change)
                    safelyObservedURLs.insert(url)
                }
            }
        }

        if !unresolved.isEmpty {
            for target in affectedTargets {
                deferredTargets[target]?.blockers.formUnion(unresolvedURLs)
            }
            // A partial revert must still report the membership failure.
            // Retire matching edits here so a fully reverted target can
            // reload on the next save without waiting on this source.
            discardMatchingSources(noChangeURLs, in: affectedTargets)
            return .owing(.rejected(EmberError(stage: .classify, subject: "source modules",
                                                reason: unresolved.joined(separator: "\n"),
                                                recovery: requiresConfiguration ? .configure : .rebuild)),
                          targets: affectedTargets, excluding: noChangeURLs)
        }

        var newlyUnblockedTargets: Set<String> = []
        for target in Array(deferredTargets.keys) {
            guard var deferred = deferredTargets[target] else { continue }
            let wasBlocked = !deferred.blockers.isEmpty
            deferred.blockers.subtract(safelyObservedURLs)
            if wasBlocked && deferred.blockers.isEmpty {
                newlyUnblockedTargets.insert(target)
            }
            deferredTargets[target] = deferred
        }

        if let refusal {
            for target in affectedTargets {
                deferredTargets[target]?.blockers.formUnion(refusedURLs)
            }
            return .owing(.rejected(refusal), targets: affectedTargets, excluding: noChangeURLs)
        }

        let reverted = noChangeURLs.filter { reportedUnresolved[$0] != nil }
        if !reverted.isEmpty {
            // Recheck membership before dropping the last URL of a
            // blocked target. A source saved on its own has no such link
            // and must never become a blocker just because we retried.
            var retry: Set<URL> = []
            for deferred in deferredTargets.values where !deferred.urls.isDisjoint(with: reverted) {
                retry.formUnion(deferred.blockers.intersection(unresolvedSources))
            }
            // Re-read still-pending siblings of the failed poll across modules.
            for url in reverted {
                retry.formUnion((reportedUnresolved[url] ?? []).filter { reportedUnresolved[$0] != nil })
            }
            retry.subtract(urls)
            retry.subtract(inputURLs)
            if !retry.isEmpty {
                return .settled(await handle(changes: input + retry, added: added))
            }

            let allMatched = deferredTargets.values.allSatisfy { $0.urls.isSubset(of: noChangeURLs) }
            if allMatched || uncertain != nil {
                // A manifest-less watch also captured the binary's UUIDs
                // when it took its source baselines. A manual build invalidates
                // that comparison even when the replacement proves its build.
                if let primedBuildUUIDs, Set(buildUUIDs) != primedBuildUUIDs {
                    return .owing(.rejected(buildChangedError()), targets: [], excluding: [])
                }
                // Synchronous through the decision: no suspension can clear
                // a report or switch baselines between the check and commit.
                let epoch = processEpoch
                let pid = currentBuildProcessID()
                if let pid { processDidConnect(pid) }
                if epoch != processEpoch {
                    return .settled(await handle(changes: input, added: added))
                }
                if let uncertain {
                    return .owing(.sessionUncertain(uncertain), targets: affectedTargets, excluding: noChangeURLs)
                }
                guard pid != nil else {
                    let failure = Self.loadFailure(from: IPCServer.IPCError.notConnected, subject: subject)
                    return .owing(.rejected(failure), targets: affectedTargets, excluding: noChangeURLs)
                }
            }
        }

        discardMatchingSources(noChangeURLs, in: affectedTargets)
        if !reverted.isEmpty, deferredTargets.isEmpty {
            return .settled(.unchanged(urls: reverted.sorted { $0.path < $1.path }))
        }

        var candidateTargets = directlyTouchedTargets.union(newlyUnblockedTargets)
        candidateTargets = Set(candidateTargets.filter { deferredTargets[$0] != nil })
        guard !candidateTargets.isEmpty else {
            // A separate failed poll must stay local to its own targets.
            // Tell the caller what still needs a save instead of committing
            // those unrelated edits or waiting indefinitely.
            if !reverted.isEmpty, !reportedUnresolved.isEmpty {
                let names = reportedUnresolved.keys.map(\.lastPathComponent).sorted().joined(separator: ", ")
                return .owing(.rejected(EmberError(
                    stage: .classify, subject: subject,
                    reason: "another failed save is still pending. Edit and save: \(names)",
                    recovery: .editAndRetry)), targets: [], excluding: [])
            }
            return .settled(.ignored)
        }

        let unresolvedBlockers = candidateTargets.reduce(into: Set<URL>()) {
            blockers, target in
            blockers.formUnion(deferredTargets[target]?.blockers ?? [])
        }
        if !unresolvedBlockers.isEmpty {
            // Every target participating in this poll waits on the same union;
            // this preserves the poll as one unit without retaining snapshots.
            for target in candidateTargets {
                deferredTargets[target]?.blockers.formUnion(unresolvedBlockers)
            }
            let names = unresolvedBlockers.map(\.lastPathComponent).sorted()
                .joined(separator: ", ")
            return .owing(.rejected(EmberError(
                stage: .classify, subject: "\(urls.count) source files",
                reason: "a deferred atomic reload is still waiting for a safe event from: \(names)",
                recovery: .editAndRetry)), targets: affectedTargets, excluding: noChangeURLs)
        }

        let currentByURL = Dictionary(
            uniqueKeysWithValues: currentChanges.map { ($0.url, $0) })
        let effectiveChanges = candidateTargets.flatMap { target in
            (deferredTargets[target]?.urls ?? []).compactMap { currentByURL[$0] }
        }

        // An addition with no changed caller is deliberately left pending. It
        // joins a later atomic patch when another file begins to use it, but a
        // carried-only image would register no replacement and change nothing.
        let observable = effectiveChanges.filter(\.requiresImage)
            .sorted { $0.url.path < $1.url.path }
        guard !observable.isEmpty else { return .settled(.ignored) }

        let selectedTargetKeys = Set(observable.map { targetKey($0.resolution) })
        subject = observable.count == 1
            ? observable[0].url.lastPathComponent
            : "\(observable.count) source files"
        var preparedTargets: [PreparedTarget] = []
        for selectedTarget in selectedTargetKeys.sorted() {
            guard let resolution = observable.first(where: {
                targetKey($0.resolution) == selectedTarget
            })?.resolution else { continue }
            let prepared = (deferredTargets[selectedTarget]?.urls ?? [])
                .compactMap { currentByURL[$0] }
                .sorted { $0.url.path < $1.url.path }
            let preparedURLs = Set(prepared.map(\.url))
            var contributions = prepared.map {
                PatchContribution(url: $0.url, index: $0.index, plan: $0.plan)
            }

            // A declaration added by an earlier patch exists only in that
            // module's patch object. Re-emit the module's complete session
            // contribution in every later image that touches the module.
            for url in memories.keys.sorted(by: { $0.path < $1.path })
                where !preparedURLs.contains(url) {
                guard let rememberedResolution = try? resolver.resolve(url).get(),
                      targetKey(rememberedResolution) == selectedTarget,
                      let baseline = baselines[url] else { continue }
                let index = baselineIndexes[url] ?? DeclarationIndexer.index(source: baseline)
                baselineIndexes[url] = index
                guard let memory = memories[url] else { continue }
                let carried = memory.carried.compactMap { index.patchable[$0] }
                    .sorted { $0.identity < $1.identity }
                let replacements = memory.replaced.subtracting(memory.carried)
                    .compactMap { index.patchable[$0] }
                    .sorted { $0.identity < $1.identity }
                guard !carried.isEmpty || !replacements.isEmpty else { continue }
                contributions.append(PatchContribution(
                    url: url, index: index,
                    plan: PatchPlan(replacements: replacements, carried: carried)))
            }

            let module = resolution.module
            let targetSubject = prepared.count == 1
                ? prepared[0].url.lastPathComponent
                : "\(prepared.count) source files in \(module)"
            guard inventory.isPatchable(module) else {
                let setting = resolution.manifest == nil
                    ? "Add -Xfrontend -enable-implicit-dynamic to this target's OTHER_SWIFT_FLAGS."
                    : """
                        Xcode does not pass OTHER_SWIFT_FLAGS into Swift package targets, \
                        so a package needs the setting in its own manifest:

                            .target(name: "\(resolution.packageTarget ?? module)", swiftSettings: [
                                .unsafeFlags(["-Xfrontend", "-enable-implicit-dynamic"],
                                             .when(configuration: .debug))
                            ])
                        """
                return .owing(.rejected(EmberError(
                    stage: .classify, subject: targetSubject,
                    reason: """
                        \(module) exports no dynamic replacement keys, so nothing in it \
                        can be replaced.

                        \(setting)

                        Patchable modules in this build: \(inventory.patchableModules.joined(separator: ", "))
                        """,
                    recovery: .configure)), targets: affectedTargets, excluding: noChangeURLs)
            }

            let flags: [String]
            switch resolver.compilerSettings(for: resolution) {
            case .flags(let targetFlags):
                flags = targetFlags
            case .unknown(let reason):
                return .owing(.rejected(EmberError(
                    stage: .classify, subject: targetSubject,
                    reason: "\(module)'s compiler settings are unavailable: \(reason)",
                    recovery: .configure)), targets: affectedTargets, excluding: noChangeURLs)
            }
            preparedTargets.append(PreparedTarget(
                key: selectedTarget, resolution: resolution, changes: prepared,
                urls: preparedURLs, contributions: contributions, flags: flags))
        }

        let contributions = preparedTargets.flatMap(\.contributions)
        let declarations = contributions.flatMap(\.plan.replacements)
        let carried = contributions.flatMap(\.plan.carried)
        var effectiveIndexes = currentIndexes
        for change in preparedTargets.flatMap(\.changes) {
            effectiveIndexes[change.url] = change.index
        }

        // Syntax can identify the boundary call but cannot reproduce overload
        // resolution for a method declared in another source file of the app
        // module. Include the new indexes for every file in this batch: using
        // their old baselines here would allow the first half of an unsafe
        // multi-file edit into the process.
        for contribution in contributions
            where contribution.plan.replacements.contains(where: \.requiresAnyViewBoundaryValidation) {
            if let conflict = emberBoundaryNameConflict(
                excluding: contribution.url, updatedIndexes: effectiveIndexes) {
                return .owing(.rejected(EmberError(
                    stage: .classify, subject: contribution.url.lastPathComponent,
                    reason: """
                        \(conflict.lastPathComponent) declares `emberable`, which is \
                        reserved while a SwiftUI body uses the ember boundary. A \
                        shadowing overload can remove `AnyView`; rename it and rebuild.
                        """,
                    recovery: .rebuild)), targets: affectedTargets, excluding: noChangeURLs)
            }
        }

        // A callee's `#function` default expands at the call site, which for
        // a patched body is the patch: the generated name, not the caller's.
        // The literal is not in the edited body, so the index cannot see it;
        // every watched source is a possible callee, with this batch's files
        // at their new text.
        //
        // Only bodies that differ from the running build are checked. A
        // remembered body re-emitted from an earlier patch was checked when it
        // first loaded, and its callees' signatures cannot have changed since
        // without a rebuild; rechecking it only let a newly added, same-named
        // function block every later save in the module.
        let updatedSources = Dictionary(
            preparedTargets.flatMap(\.changes).map { ($0.url, $0.current) },
            uniquingKeysWith: { _, new in new })
        let callees = magicDefaultCallees(updatedSources: updatedSources)
        for contribution in contributions where !callees.isEmpty {
            let running = baselineIndexes[contribution.url]
            let fresh = (contribution.plan.replacements + contribution.plan.carried).filter {
                running?.patchable[$0.identity]?.body != $0.body
            }
            guard let call = MagicDefaultArguments.firstOffendingCall(in: fresh, callees: callees)
            else { continue }
            let argument = call.label.map { "`\($0):`" } ?? "its \(call.literal) argument"
            return .owing(.rejected(EmberError(
                stage: .classify, subject: contribution.url.lastPathComponent,
                reason: """
                    \(call.caller) calls \(call.callee) without \(argument), whose default \
                    is \(call.literal). A default argument is evaluated at the call site, \
                    which for a reloaded body is the patch, so it would report the \
                    patch's generated declaration or file instead of this one. Pass \
                    the argument explicitly and save again, or rebuild.
                    """,
                recovery: .editAndRetry)), targets: affectedTargets, excluding: noChangeURLs)
        }

        // After every source-only filter. A poisoned session should not hide a
        // useful classification error, but no compile or transfer may begin
        // while the process is undescribable.
        //
        // The connected process is checked here for a Simulator app too. Its
        // connect reaches the coordinator from a task of its own, so a save
        // can arrive first; a patch computed against the previous process's
        // baselines would leave a relaunched one with only the latest delta.
        let epochBeforeCheck = processEpoch
        if let physicalDevice {
            if let processId = physicalDevice.connectedProcess() {
                processDidConnect(processId)
                physicalProcessId = processId
            }
        } else if let hello = server.currentSession?.hello, provesCurrentBuild(hello) {
            processDidConnect(hello.processId)
        }
        if processEpoch != epochBeforeCheck {
            // This batch was classified against the previous process's
            // baselines. Classify it again against the build's, with the
            // sources the relaunch left pending. The redo goes through
            // `handle`, so it records its own report; this run owes nothing.
            return .settled(await handle(changes: input, added: added))
        }
        if let uncertain {
            // URLs stay deferred. A later event after relaunch re-reads their
            // current contents instead of reviving a stored snapshot.
            return .owing(.sessionUncertain(uncertain),
                          targets: affectedTargets, excluding: noChangeURLs)
        }

        do {
            let units = try timeline.measure(.generate) {
                try preparedTargets.map { target in
                    let files = target.contributions.map { contribution in
                        PatchFilePlan(
                            plan: contribution.plan, imports: contribution.index.imports,
                            privateImportOf: contribution.index.declaresFileLocal
                                ? contribution.url.lastPathComponent : nil)
                    }
                    return PatchCompiler.CompilationUnit(
                        module: target.resolution.module,
                        sources: try ReplacementGenerator.generateFiles(
                            module: target.resolution.module, generation: next, files: files),
                        flags: target.flags)
                }
            }
            let artifact = try compiler.compile(
                units: units, generation: next, timeline: timeline)

            let delivered = try timeline.measure(.transfer) {
                if let deliverOverride { return try deliverOverride(artifact.imageURL) }
                if let physicalDevice { return try physicalDevice.deliver(artifact.imageURL) }
                guard let simulatorContainer else {
                    throw EmberError(stage: .transfer, subject: artifact.imageURL.lastPathComponent,
                                      reason: "no app-container transport was configured",
                                      recovery: .configure)
                }
                return try simulatorContainer.deliver(artifact.imageURL)
            }

            // Carried declarations replace nothing and are absent from the
            // runtime's section count. Every actual replacement from every
            // contributing file must be present before the batch can stand.
            let expected = declarations.reduce(0) { $0 + $1.replacementCount }
            var verified = false
            var counted: Int?
            var refreshed: String?
            let start = DispatchTime.now().uptimeNanoseconds
            let patchBuildUUIDs = buildUUIDs
            if let baselineBuildUUIDs, Set(patchBuildUUIDs) != baselineBuildUUIDs {
                throw buildChangedError()
            }
            let request = LoadPatchRequest(generation: next, path: delivered.path,
                                           buildIdentity: context.identity,
                                           buildUUIDs: patchBuildUUIDs,
                                           declarations: declarations.map(\.displayName))
            let result: LoadPatchResult
            // The process this request is for, fixed before anything is
            // awaited. A device reply names the process that answered it; a
            // socket request is attributed to the session it was written to.
            var recipient = physicalDevice == nil ? nil : physicalProcessId
            let epochAtSend = processEpoch
            do {
                if let physicalDevice {
                    let reply = try await physicalDevice.requestLoad(request)
                    recipient = reply.processId
                    physicalProcessId = reply.processId
                    result = reply.result
                } else {
                    let sent = await server.requestReportingRecipient(
                        type: "loadPatch", payload: request, expecting: LoadPatchResult.self)
                    recipient = sent.recipient
                    result = try sent.result.get()
                }
            } catch {
                timeline.record(.load, since: start, success: false)
                let failure = Self.loadFailure(from: error, subject: subject)
                throw Self.cannotDescribeProcess(after: error)
                    ? poison(failure, process: recipient) : failure
            }

            switch result {
            case .loaded(let echoed, _, let registered, let refresh):
                timeline.record(.load, since: start, success: true)
                guard echoed == next else {
                    throw poison(EmberError(
                        stage: .register, subject: subject,
                        reason: "asked the app to load g\(next) and it answered about g\(echoed)",
                        recovery: .restart), process: recipient)
                }
                if let registered, registered < expected {
                    throw poison(EmberError(
                        stage: .register, subject: subject,
                        reason: registered == 0
                            ? "the patch loaded and registered no replacements at all"
                            : "the patch registered \(registered) replacements; \(expected) were generated",
                        recovery: .restart), process: recipient)
                }
                verified = registered == expected
                counted = registered
                refreshed = refresh
            case .rejected(let reason):
                timeline.record(.load, since: start, success: false)
                throw EmberError(stage: .load, subject: subject,
                                  reason: reason, recovery: .rebuild)
            case .failed(let stage, let message):
                timeline.record(stage, since: start, success: false)
                let isUncertain = Self.cannotDescribeProcess(afterRuntimeStage: stage)
                let failure = EmberError(stage: stage, subject: subject, reason: message,
                                          recovery: isUncertain ? .restart : .editAndRetry)
                throw isUncertain ? poison(failure, process: recipient) : failure
            }

            // Awaiting the answer let other work onto the actor. If a
            // relaunch was noticed meanwhile, the baselines now describe a
            // process this image was never computed for; if the answer came
            // from a process other than the one described, that process loaded
            // a patch computed for its predecessor. Either way the sources stay
            // pending for the next save instead of being recorded as applied.
            guard processEpoch == epochAtSend else { throw relaunchedDuringLoad(next, subject: subject) }
            if let recipient { processDidConnect(recipient) }
            guard processEpoch == epochAtSend else { throw relaunchedDuringLoad(next, subject: subject) }

            // The only commit point. Nothing above changes the sources the
            // coordinator believes the process represents.
            generation = next
            for target in preparedTargets {
                for change in target.changes {
                    if buildTimeSources[change.url] == nil {
                        buildTimeSources[change.url] = BuildTimeSource(text: baselines[change.url])
                    }
                    baselines[change.url] = change.current
                    baselineIndexes[change.url] = change.index
                    memories[change.url, default: SessionMemory()].remember(change.plan)
                }
                // A reload resolves whatever failure was reported for these
                // files; a later revert to the *new* content is a change from
                // the baseline, not a return to it, so it reloads on its own.
                for url in target.urls { reportedUnresolved.removeValue(forKey: url) }
                if var deferred = deferredTargets[target.key] {
                    deferred.urls.subtract(target.urls)
                    if deferred.urls.isEmpty {
                        deferredTargets.removeValue(forKey: target.key)
                    } else {
                        deferredTargets[target.key] = deferred
                    }
                }
            }
            return .settled(.applied(generation: next,
                                      declarations: declarations.map(\.displayName),
                                      carried: carried.map(\.displayName),
                                      verified: verified,
                                      registered: counted.map { ($0, expected) },
                                      refreshed: refreshed,
                                      oneShot: Self.oneShotLifecycleMethods(among: declarations),
                                      timeline: timeline))
        } catch let error as EmberError {
            // The target's URLs remain deferred. The next event re-reads every
            // one, so a failed compile or load cannot commit a stale snapshot.
            return .owing(.rejected(error), targets: affectedTargets, excluding: noChangeURLs)
        } catch {
            return .owing(.rejected(EmberError(stage: .verify, subject: subject,
                                               reason: "unattributed failure: \(error)", recovery: .rebuild)),
                          targets: affectedTargets, excluding: noChangeURLs)
        }
    }

    /// Every watched source's magic-default callees, excluded sources
    /// included: a callee there is still in the running binary and still
    /// expands its default wherever the patch calls it.
    private func magicDefaultCallees(updatedSources: [URL: String]) -> [MagicDefaultCallee] {
        var sources = excludedSafetyBaselines
        sources.merge(baselines) { _, watched in watched }
        sources.merge(updatedSources) { _, updated in updated }
        var all: [MagicDefaultCallee] = []
        for (url, source) in sources {
            if let cached = magicDefaultCallees[url], cached.source == source {
                all += cached.callees
                continue
            }
            let callees = MagicDefaultArguments.callees(in: source)
            magicDefaultCallees[url] = (source, callees)
            all += callees
        }
        return all
    }

    /// A declaration in another file from the running build that can shadow
    /// the adapter's modifier. The edited file was already checked by its
    /// FileIndex. Excluded sources use their build-time text: ignored edits do
    /// not change the code already loaded in the process.
    private func emberBoundaryNameConflict(
        excluding edited: URL, updatedIndexes: [URL: FileIndex] = [:]
    ) -> URL? {
        guard let editedResolution = try? resolver.resolve(edited).get() else { return nil }
        let candidates = Set(baselines.keys).union(excludedSafetyBaselines.keys)
            .union(updatedIndexes.keys)
            .sorted { $0.path < $1.path }
        for candidate in candidates where candidate != edited {
            guard (try? resolver.resolve(candidate).get()) == editedResolution else { continue }
            if let index = updatedIndexes[candidate], index.declaresEmberable {
                return candidate
            }
            guard updatedIndexes[candidate] == nil,
                  let source = baselines[candidate] ?? excludedSafetyBaselines[candidate]
            else { continue }
            if DeclarationIndexer.index(source: source).declaresEmberable { return candidate }
        }
        return nil
    }
}

/// Everything that depends on the app living in a simulator container.
/// Isolated here so that the rest of the daemon does not learn about `simctl`.
final class SimulatorContainer: @unchecked Sendable {
    let bundleIdentifier: String
    let deviceIdentifier: String?
    private let lock = NSLock()
    private var cached: URL?
    /// The data container to use instead of asking `simctl`, for tests.
    private let containerOverride: URL?
    private var sessionToken = ""

    /// Delivered images kept in the inbox, the same number the device runtime
    /// keeps in its own. A loaded image stays mapped after its file is gone,
    /// and without a limit every save of every watch session left one behind.
    static let retainedPatchCount = 32

    init(bundleIdentifier: String, deviceIdentifier: String? = nil, dataContainer: URL? = nil) {
        self.bundleIdentifier = bundleIdentifier
        self.deviceIdentifier = deviceIdentifier
        self.containerOverride = dataContainer
    }

    /// Forgets the cached path. Called when the app goes away, because a
    /// reinstall gives it a new container.
    func invalidate() {
        lock.withLock { cached = nil }
    }

    /// Cached, because asking is expensive and the answer does not change
    /// while an install stays put.
    ///
    /// Measured at about 106 ms per call against 11 ms for the copy it exists
    /// to locate, so a third of the whole reload was spent launching `simctl`
    /// to be told the same path again.
    private func dataContainer() throws -> URL {
        if let containerOverride { return containerOverride }
        if let cached = lock.withLock({ cached }) { return cached }

        let result = try Subprocess.run(
            "/usr/bin/xcrun",
            arguments: Self.containerArguments(
                bundleIdentifier: bundleIdentifier, deviceIdentifier: deviceIdentifier))
        let path = result.combinedOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.exitCode == 0, !path.isEmpty else {
            throw EmberError(stage: .transfer, subject: bundleIdentifier,
                              reason: "could not find the app container: \(path)",
                              recovery: .restart)
        }
        let url = URL(fileURLWithPath: path)
        lock.withLock { cached = url }
        return url
    }

    static func containerArguments(bundleIdentifier: String, deviceIdentifier: String?) -> [String] {
        ["simctl", "get_app_container", deviceIdentifier ?? "booted", bundleIdentifier, "data"]
    }

    /// The daemon publishes where to reach it into the app's own Documents
    /// directory. That is a path the runtime can always read, which a
    /// well-known host path is not.
    func writeSession(port: UInt16, token: String, buildIdentity: String,
                      buildUUIDs: [String], beforeWriting: ((URL) throws -> Void)? = nil) throws {
        lock.withLock { sessionToken = token }
        let documents = try dataContainer().appendingPathComponent("Documents", isDirectory: true)
        // Stable protocol identifier for existing runtimes.
        let session = documents.appendingPathComponent("splice-session.json")
        try beforeWriting?(session)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        let payload: [String: Any] = ["port": Int(port), "token": token,
                                      "buildIdentity": buildIdentity, "buildUUIDs": buildUUIDs]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: session, options: .atomic)
    }

    func deliver(_ image: URL) throws -> URL {
        let inbox = try dataContainer()
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("Patches", isDirectory: true)
        // The same reason, and the same name, as the device bridge. A watch
        // restart begins at g1 again while the app may still be the same
        // process, and dyld keys loaded images by path: reusing
        // Patch_001.dylib would hand back the image already loaded and report
        // a reload that changed nothing. The runtime finds the loaded image by
        // the last path component, so that is what has to be unique; the local
        // artifact keeps its inspectable generation name.
        let token = lock.withLock { sessionToken }
        let destination = inbox.appendingPathComponent(
            "\(token.prefix(8))-\(UUID().uuidString)-\(image.lastPathComponent)")
        do {
            try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: image, to: destination)
            // A copy keeps the source's date, and the pruning below orders by
            // it.
            try? FileManager.default.setAttributes([.modificationDate: Date()],
                                                   ofItemAtPath: destination.path)
        } catch {
            // FileManager throws plain NSErrors. Without translating them here
            // the coordinator's catch-all labelled a full disk or a vanished
            // container as a GENERATE failure and told the developer to fix
            // their source.
            throw EmberError(stage: .transfer, subject: image.lastPathComponent,
                              reason: "could not copy the patch into the app container: \(error.localizedDescription)",
                              recovery: .restart)
        }
        prune(inbox, keeping: destination)
        return destination
    }

    /// Keeps the newest images, and always the one just delivered. Best
    /// effort: an image that cannot be removed costs disk space, not a reload.
    private func prune(_ inbox: URL, keeping delivered: URL) {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: inbox, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
        else { return }
        let older = files.filter {
            $0.lastPathComponent != delivered.lastPathComponent
                && (try? $0.resourceValues(forKeys: keys).isRegularFile) == true
        }
        guard older.count >= Self.retainedPatchCount else { return }
        let oldestFirst = older.sorted { lhs, rhs in
            let left = (try? lhs.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast
            let right = (try? rhs.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast
            if left == right { return lhs.lastPathComponent < rhs.lastPathComponent }
            return left < right
        }
        for file in oldestFirst.dropLast(Self.retainedPatchCount - 1) {
            try? FileManager.default.removeItem(at: file)
        }
    }
}

/// A different process of the build being watched connected after patches
/// had been applied to the one before it.
///
/// The new process started from the built binary, so none of those patches
/// are in it. The coordinator has gone back to the build's baselines; the
/// sources that still differ from the build are pending and are applied
/// together with the next save. Nothing is reloaded until then.
public struct ProcessRestart: Sendable, Equatable {
    public let processId: Int32
    public let previousProcessId: Int32
    /// Sources that differ from the build, sorted by path.
    public let pending: [URL]

    public init(processId: Int32, previousProcessId: Int32, pending: [URL]) {
        self.processId = processId
        self.previousProcessId = previousProcessId
        self.pending = pending
    }
}

/// A replaced declaration that has already run, and how far out of reach the
/// new body is.
public struct OneShotNote: Sendable, Equatable {
    public let name: String
    public let scope: OneShotScope

    public init(name: String, scope: OneShotScope) {
        self.name = name
        self.scope = scope
    }
}

public enum OneShotScope: Sendable, Equatable {
    /// Another one can be made inside this process, and it will run the new
    /// body: a view controller, a view, a scene.
    case instance
    /// There is one per process. A relaunch is the only way to make another,
    /// and a relaunched process starts from the built binary with no patch in
    /// it, so the new body needs a build rather than a restart.
    case process
}
