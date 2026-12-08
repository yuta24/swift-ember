# PRD: Swift Hot Reload Runtime

> Status: Draft\
> Audience: OSS contributors, maintainers, coding agents (including
> Claude Code)\
> Working name: `SwiftHotReload`\
> Initial target: iOS Simulator and development devices / Debug builds, deployment target iOS 16+\
> Last updated: 2026-08-29

## 1. Summary

SwiftHotReload is an open-source development tool that reduces the
edit-build-run-debug loop for Swift iOS applications.

The initial product goal is to allow a developer to modify eligible
Swift function bodies, save the source file, and apply the new
implementation to an already-running iOS process without
restarting the application or discarding application state.

The project deliberately does **not** attempt to implement a Swift
virtual machine or replace the Swift compiler. It reuses the active
Xcode Swift toolchain and Swift runtime facilities, especially dynamic
replacement, and initially uses normal Mach-O dynamic loading. LLVM
ORC/JITLink is a later optimization path, not an MVP dependency.

## 2. Problem

A conventional iOS development loop often requires:

1.  Edit Swift source.
2.  Recompile a target.
3.  Relink the application.
4.  Relaunch or reinstall it.
5.  Reproduce navigation and application state.
6.  Reach the code path being debugged.
7.  Observe the result.

For applications with slow builds, authentication flows, deep
navigation, network state, or expensive setup, the time between editing
code and observing behavior is disproportionately high.

SwiftUI Preview solves part of the UI iteration problem, but it is not a
general replacement for modifying arbitrary logic in the stateful,
running application.

## 3. Product vision

The desired experience is:

``` text
Run app in iOS Simulator or on a development device
        |
        v
Navigate to desired state
        |
        v
Edit eligible Swift code
        |
        v
Save
        |
        v
Compile only the patch
        |
        v
Load replacement
        |
        v
Continue using the same process and state
```

Target interaction latency should eventually feel closer to
scripting-language iteration than to a full Xcode rebuild.

## 4. Goals

### 4.1 MVP goals

-   Support iOS Simulator and same-Team-signed physical-device Debug builds with an iOS 16 or later deployment
    target.
-   Use the exact Swift/Xcode toolchain used to build the target.
-   Detect Swift source changes.
-   Identify changes that are eligible for hot replacement.
-   Generate and compile replacement code.
-   Load a replacement image into the running application.
-   Replace eligible Swift function implementations.
-   Preserve the process, heap objects, navigation state, and other
    runtime state.
-   Support methods on `class`, `struct`, and `enum` where replacement
    semantics permit it.
-   Support ordinary functions and computed-property accessors where
    practical.
-   Produce actionable diagnostics when a change cannot be hot reloaded.
-   Fall back cleanly to "restart/rebuild required" rather than
    attempting unsafe replacement.
-   Require no source changes in Release builds.

### 4.2 Developer-experience goals

A successful reload should produce concise feedback such as:

``` text
🔥 Hot reloaded 3 declarations in 284 ms
```

An unsupported edit should explain why:

``` text
⚠️ Hot reload unavailable:
User.swift changed stored-property layout.
Full rebuild required.
```

### 4.3 Long-term goals

-   Sub-second median hot-reload latency on medium-sized projects.
-   SwiftUI-oriented reload support with state preservation.
-   UIKit support. Method bodies reload on the instance already on
    screen, and the runtime invalidates layout and reloads lists so the
    edit is visible; `viewDidLoad` is reported as already run rather
    than silently missed. DESIGN.md section 13a.
-   async/await and actor-aware replacement.
-   Generic function support where ABI-compatible.
-   Multi-module projects and Swift packages. Local packages work: the
    module is inferred from the path and verified against the keys the
    built binary exports, and a package that has not opted in gets a
    refusal naming it rather than silence. Binary and versioned
    dependencies remain out of reach, since `unsafeFlags` is refused
    there and their sources are not being edited anyway. Changes in several
    editable modules compile under their individual contexts and link into one
    image, so the runtime never sees a successful module prefix.
-   Persistent compiler process to reduce frontend startup cost.
-   Replace conventional dylib linking with LLVM ORC/JITLink if
    profiling shows meaningful benefit.
-   IDE/editor-independent operation.
-   Optional integrations for Xcode, VS Code, Cursor, and agentic coding
    tools.

## 5. Non-goals

The following are explicitly outside the MVP:

-   App Store runtime code delivery.
-   Production hot patching.
-   Running downloaded Swift code in shipping applications.
-   Supporting Release/optimized builds.
-   Implementing a Swift interpreter or VM.
-   Reimplementing Swift parsing, type checking, SIL, ARC, generics, or
    concurrency.
-   Supporting arbitrary ABI-incompatible source edits.
-   Migrating existing value layouts after stored properties change.
-   Guaranteeing compatibility with private/underscored Swift compiler
    features across toolchains.
-   Replacing Xcode's build system.

## 6. Target users

### Primary

Swift/iOS engineers working on:

-   large applications,
-   stateful flows,
-   SwiftUI applications,
-   UIKit applications,
-   complex debugging sessions,
-   applications with expensive startup/navigation.

### Secondary

-   framework authors,
-   compiler/runtime researchers,
-   OSS contributors,
-   developer-tooling teams.

## 7. Core use cases

### UC-1: Replace a method body

Given:

``` swift
struct Price {
    var value: Int

    dynamic func formatted() -> String {
        "\(value)"
    }
}
```

The developer changes only the implementation. The existing application
process remains alive and subsequent calls execute the replacement.

### UC-2: Replace a mutating struct method

An existing struct value remains in memory. The implementation of a
`mutating` method changes without changing the struct layout. Subsequent
invocations use the replacement implementation.

### UC-3: Preserve deep application state

The developer navigates through login and multiple screens, changes an
eligible ViewModel/service method, reloads it, and tests the new
behavior without navigating again.

### UC-4: Reject a layout-changing edit

A developer adds a stored property to a struct or class. The tool
detects an ABI/layout-changing edit and reports that a full rebuild is
required.

### UC-5: SwiftUI iteration

A developer modifies eligible View behavior and receives a reload
without restarting the process. SwiftUI-specific support may use
additional debug infrastructure and is allowed to have stricter
compatibility rules than core function replacement.

## 8. Change classification

Every detected edit MUST be classified before application.

### Tier A: Hot patch

Verified against Xcode 27.0 Beta 6 / Swift 6.4 on both the macOS host
and an arm64 iOS Simulator (iOS 27.0); see `DESIGN.md` Appendix A.

-   function body change,
-   method body change (`class`, `struct`, `enum`, `final`),
-   computed getter/setter body change,
-   `mutating` method body change,
-   `async`, `throws`, and `async throws` function body change,
-   `actor`-isolated and `@MainActor` method body change,
-   protocol witness and protocol extension default implementation body
    change, for both direct and existential dispatch,
-   static and class method body change,
-   `@objc` method body change on an `NSObject` subclass,
-   generic function body change under `-Onone`,
-   `override` method and computed-property body change, including a body
    that calls `super`, and including one reached through `objc_msgSend`
    rather than Swift's vtable. The replacement is a separate declaration
    bound to the original's key, so an extension accepts it although an
    override could not go there,
-   a declaration added by the edit --- a new helper function, a new method,
    a new computed property. The patch carries it rather than replacing
    anything, and nothing in the running binary can call it, so it displaces
    nothing,
-   `private` and `fileprivate` body change, and any body that reads private
    state or names a private type. These need
    `-Xfrontend -enable-private-imports` on the module's build, which gives
    them replacement keys like any other declaration; the patch names them
    through `@_private(sourceFile:)`. Without the setting they are refused at
    COMPILE with the setting spelled out,
-   a SwiftUI `body` change when the file imports `EmberSwiftUI` directly, the
    enclosing View declares an instance `@ObserveEmber` stored property in
    that file, and the body's outermost expression is `.emberable()` before
    and after the edit. The observer causes SwiftUI to evaluate the replacement
    after load; the modifier fixes the stored child at `AnyView`. A `Text` to
    `VStack` change in a `List` renders without an abort and preserves the
    View's existing `@State`. Both opt-ins are no-ops in Release.
-   one watcher batch containing eligible body changes from several editable
    modules. Each module is compiled separately with its own effective flags;
    every object is linked into one image and crosses one runtime load boundary.

### Tier B: Potentially hot reloadable

Requires validation and may be introduced incrementally:

-   generic implementation change under any configuration other than
    `-Onone`, where specialization may bypass the replacement,
-   changes reached only through binary-only dependency modules,

### Tier C: Hot restart / rebuild required

Examples:

-   stored property added/removed,
-   stored property type changed,
-   enum case added/removed,
-   declaration signature changed,
-   generic signature changed incompatibly,
-   superclass changed,
-   ABI-relevant conformance/layout changes,
-   build settings changed,
-   imported module graph changed in an unsupported way,
-   any declaration returning an opaque result type, except the explicitly
    erased SwiftUI `body` shape in Tier A. Changing the type
    behind `some P` passes both the compiler and the loader without a
    diagnostic and is then undefined at runtime, observed variously as
    the new value, as garbage, and as a crash. `some View` fails
    differently rather than not at all: the eraser makes it concrete and
    then the graph aborts on a storage cast (section 13.1),
-   `@inlinable` or `@_transparent` declaration body changed. Implicit
    dynamic does not cover these,
-   property observer (`willSet`/`didSet`) body changed; these have real
    backing storage despite looking like accessors,
-   operator declaration body changed,
-   protocol requirement changed,
-   an `override` or `@objc` declaration *added*, rather than changed. A
    patch can only add a member through an extension, which may declare
    neither,
-   a declaration added that overloads a name already in the binary, which
    changes what existing code resolves to,
-   a declaration removed. The original stays in the binary and nothing can
    say what still calls it,
-   a body using `#function`, `#file`, `#fileID`, `#line` or the other
    source-location literals. They expand against the declaration the patch
    emits rather than the original. A literal reaching the body through a
    callee's *default argument* --- `function: String = #function` --- is
    evaluated at the call site and expands in the patch too. A call that
    leaves such a default to a watched function is refused as well, matched by
    name against every watched source. Callees outside the watched sources,
    such as the standard library's `fatalError`, `precondition` and `assert`,
    are not checked: those defaults only reach a failure message,
-   a computed property gaining or losing an accessor.

Safety rule: unknown changes are Tier C.

The last three are rejected by the compiler when the patch is built, so
they fail closed even if the classifier misses them. The opaque result
type case is not, which is why the classifier exists.

## 9. Functional requirements

### FR-1 Toolchain discovery

The tool MUST discover and use the active build's Swift
compiler/toolchain rather than shipping a separately versioned Swift
compiler.

For an Xcode project, terminal commands read the resolved settings from
`xcodebuild` and accept `--derived-data-path` to match the build's
`-derivedDataPath`. Scheme Build actions use the app target's exported
settings, including the actual output paths. See `DESIGN.md` section 6.2.

It SHOULD capture the original Swift compiler invocation or equivalent
build metadata, including relevant:

-   target triple,
-   SDK,
-   deployment target,
-   Swift language mode,
-   conditional compilation flags,
-   module search paths,
-   framework search paths,
-   bridging/import settings,
-   generated source/module paths.

### FR-2 Debug instrumentation

The project MUST provide a supported mechanism for making eligible
declarations dynamically replaceable in Debug builds.

The mechanism is the Swift frontend's hidden `-enable-implicit-dynamic`
option. It is a *frontend* option and MUST be passed as
`-Xfrontend -enable-implicit-dynamic`; the bare spelling is rejected by
the `swiftc` driver. Because this is not a stable public interface, the
implementation MUST isolate it behind a toolchain compatibility layer.

The option does not cover every declaration. `@inlinable`,
`@_transparent`, `private`, and `fileprivate` declarations receive no
replacement key. Patching them fails at compile time with an actionable
diagnostic, so the gap is safe, but the covered set is undocumented and
version-sensitive. The implementation MUST treat coverage as something
measured per toolchain rather than derived from a source-level rule.

The `private` and `fileprivate` rows hold only without
`-enable-private-imports`; with it they get keys like anything else, which is
what section 8 Tier A assumes. `@inlinable` and `@_transparent` have no such
route, because their callers hold the code.

### FR-3 Change detection

The daemon MUST detect modified `.swift` files.

The MVP MAY use file-level recompilation even when only one declaration
changed. In practice the implementation compiles only the changed
declarations, because the generator already knows which they are.

Detection compares modification times rather than subscribing to file
system events. Editors save atomically, by writing a temporary file and
renaming it over the original, which invalidates any descriptor held on
the old inode; comparing timestamps has no such hole.

FSEvents MAY decide when to compare, never what changed. Its
directory-level events wake the comparison early; the timed comparison
still runs, so a dropped event or a volume without FSEvents costs only
latency. While the stream runs, the timed comparison slows to every 2 s,
because a comparison costs time in proportion to the tree (139 ms for
10,000 files in a release build, which at 150 ms kept half a core busy).
A stream that cannot start keeps the 150 ms interval.

### FR-4a Build identity

Before applying a patch the runtime MUST compare the build identity it
was given against the one the daemon published for the running process,
and refuse the patch when they differ.

This is the runtime half of `DESIGN.md` section 6.3. The daemon has
always sent the identity; nothing checked it until the review that
noticed the refusal path it feeds was unreachable.

The identity MUST include something that distinguishes one build from
another, and the runtime MUST check that part against the process rather
than against the daemon. Module, target triple, SDK and compiler version
are all equal for a running app and for a newer build of the same sources,
so comparing them proved only that one daemon had written both strings.
The link target's Mach-O UUIDs -- every architecture slice, since a
Simulator binary is universal and each slice has its own -- are what the
runtime looks for among its own loaded images. The daemon MUST re-read
them whenever the binary changes rather than once per session: a rebuild
with the app still running is the case this exists to catch.

With optional source recording enabled, the build MUST record the watched
Swift source hashes with the link target's UUID set beside the built product.
In Xcode, the Build pre-action runs `xcode prepare` and the Build post-action
runs `xcode record` or `xcode start`. Both actions select the same app target
under **Provide build settings from**. At startup, the daemon MUST reject an
incomplete source scan or a mismatch with the recorded build. A build without
source proof MAY start with a visible warning. Changes after the startup
snapshot MUST be eligible for delivery from the first watcher poll.

### FR-4 Compatibility analysis

Before loading a patch, the system MUST determine whether the change is
compatible with the running program.

A conservative false negative is acceptable. An unsafe false positive is
not.

### FR-5 Patch generation

The system MUST generate replacement declarations compatible with Swift
dynamic replacement semantics.

All compatible changes observed in one watcher batch MUST be generated as one
patch generation. Classification MUST finish for the complete batch before any
part is sent to the runtime, and a refused file MUST prevent every file in that
batch from loading. An addition in one source file MAY be carried with a
replacement in another source file in the same module.

### FR-6 Patch compilation

The patch MUST be compiled using the same effective
toolchain/configuration as the running target.

The generated contributions for one accepted multi-file batch MUST be compiled
under their original module and language-mode contexts, then linked into one
loadable image. The host MUST advance every affected baseline only after that
image is confirmed loaded.

### FR-7 Runtime communication

The host daemon and runtime library MUST have a local development-only
communication channel for:

-   reload requests,
-   patch locations or payload metadata,
-   status,
-   diagnostics,
-   timing information.

### FR-8 Runtime loading

The MVP runtime SHOULD load compiled patch images using platform
dynamic-loading facilities in the iOS Simulator.

### FR-9 Replacement activation

The Swift runtime's dynamic replacement mechanism SHOULD be responsible
for redirecting replaceable functions. The project SHOULD NOT manually
patch arbitrary machine-code call sites in the MVP.

### FR-10 Diagnostics

Errors MUST be surfaced with:

-   affected declaration/file,
-   stage that failed,
-   reason,
-   recommended recovery action.

### FR-11 Recovery

A failed patch MUST NOT intentionally corrupt the running process. When
safe recovery is uncertain, the tool MUST request a rebuild/restart.

Requesting it is not enough on its own: after a load failure the daemon
also stops patching that process, because anything it reported
afterwards would be a guess layered on a state nobody can describe. It
resumes when the app reconnects. `DESIGN.md` section 17 has which
failures count and why the others do not.

### FR-12 Symbol visibility

The application MUST be built with `-enable-testing`
(`SWIFT_ENABLE_TESTABILITY = YES`) in the hot-reload-enabled Debug
configuration.

Dynamic replacement binds through a replacement key symbol. Swift emits
`internal` declarations with hidden visibility, so without this setting
those keys are absent from the dynamic symbol table and patch loading
fails at `dlopen`. `-Xlinker -export_dynamic` does not substitute for
it.

Generated patch source MUST import the application module with
`@testable`.

The tool MUST detect a missing testability setting up front and report
it as a configuration error, not as a reload failure.

### FR-13 Reload verification

A patch that loads without error but replaces nothing MUST be reported
as a failure, not a success.

Enumerating replacement keys in the running image is useful evidence,
but it is not sufficient on its own: an `@objc` member gets no native
replacement key and is replaceable regardless. Verification SHOULD
therefore rest on the compiler's own acceptance of the patch plus an
observable check, not on symbol presence alone.

Both halves exist. The compiler's acceptance is the LINK stage, which
resolves the replacement keys against the running binary and fails on a
declaration that has none. The observable check is the REGISTER stage: the
runtime reads the loaded image's own `__TEXT,__swift5_replace` section ---
the section the Swift runtime reads to bind replacements --- and reports how
many it declares. The daemon compares that against what it generated.

Zero is the failure FR-13 names. A different non-zero count means the image
is not the patch the daemon thinks it sent, and both leave a process that
cannot be described, so they end the session rather than the save. A count
the runtime could not read at all is neither: the reload is reported, and
reported as unverified, because a check that cannot run must not become a
refusal the moment a toolchain moves the section.

## 10. Performance requirements

MVP performance targets are directional, not release blockers:

  Metric                                    MVP target   Long-term target
  --------------------------------------- ------------ ------------------
  File change detection                      \< 100 ms           \< 50 ms
  Simple patch compile + load                   \< 2 s          \< 500 ms
  Runtime activation                         \< 200 ms           \< 50 ms
  Full process restart on eligible edit              0                  0

Every pipeline stage SHOULD emit timing telemetry locally for profiling.

## 11. Compatibility policy

### Swift/Xcode

-   A patch MUST be produced using the same selected Xcode/Swift
    toolchain as the original build.
-   Evidence spans Xcode 26.2 through 27.0 Beta 6. No supported case has
    differed in the configurations where it was measured; see `DESIGN.md`
    section 20 for the exact matrix and for the toolchain-specific behavior
    the exercise turned up.
-   Cross-toolchain patching is unsupported.
-   Underscored compiler/runtime behavior is treated as
    version-sensitive.
-   Compatibility MUST be feature-detected where practical.
-   Toolchain-specific behavior MUST live behind adapters.

### OS

MVP support is iOS Simulator runtimes and paired physical iOS development
devices supported by the selected Xcode. Physical delivery uses CoreDevice
container transfer and requires a Development-signed patch with the same Team
ID as the application.

The package minimum is the deployment-target floor for core function
replacement and `EmberSwiftUI`. `EmberSwiftUI` places its own `AnyView`
boundary outside the changing tree. When the deployment target selects
`DebugReplaceableView`, the unannotated `List` case aborts on iOS 26.2 and
26.5 and renders the new row on iOS 27.2. The compatibility fixtures cover
both runtime outcomes. They also exercise the opt-in at the package's iOS
16.0 deployment floor, where SwiftUI selects `AnyView`.

Physical-device support MUST fail closed when the device is unavailable, the
app is suspended, or the patch signature does not match the app's Team ID.

### Architectures

Initial priority:

1.  arm64 macOS host + arm64 iOS Simulator.
2.  arm64 physical iOS development devices.
3.  x86_64 Simulator only if contributor demand justifies it.

## 12. Security and safety

This is a local developer tool.

-   Runtime functionality MUST compile only into explicitly enabled
    Debug configurations.
-   The instrumentation flags MUST NOT reach Release. This covers
    `-Xfrontend -enable-implicit-dynamic` and `-enable-testing` alike;
    the latter widens symbol visibility and is Debug-only.
-   Release builds MUST NOT contain an active reload server by default.
-   Remote network exposure MUST NOT be enabled by default.
-   The runtime MUST present the session token on connecting, and the
    daemon MUST refuse a connection without it. Loopback is not an access
    check: any local process can dial an ephemeral port, and the daemon
    keeps one session at a time, so a second connection displaces the app.
    Every patch after that is sent elsewhere and answered, and the tool
    reports reloads that never reached the process --- which makes this a
    correctness requirement before it is a security one. The token lives in
    the session file, inside the application's own container.
-   Patch loading MUST be scoped to the current development session.
-   A physical-device patch MUST be Development-signed and its Team ID
    MUST match the running application's Team ID before transfer.
-   Physical-device requests MUST be published only after the complete patch
    image has been transferred, so the runtime cannot load a partial file.
-   Unsupported changes MUST fail closed.

## 13. OSS requirements

-   Permissive license preferred; final license decision before first
    public release.
-   Repository MUST contain reproducible build/test instructions.
    `scripts/ci.sh` is both, which is the only arrangement that stays
    true: steps that exist only inside a CI provider's configuration
    cannot be run before pushing and cannot be read out of a log.
-   Architecture and compatibility assumptions MUST be documented.
-   Compiler-private dependencies MUST be clearly marked.
-   Toolchain compatibility tests SHOULD run against multiple supported
    Xcode versions where CI availability permits. The workflow runs the
    newest toolchain on each runner image plus, separately and without
    failing the build, the oldest at or above the tested floor.
-   Contributions adding toolchain-specific workarounds MUST include
    tests or fixtures.

## 14. Success metrics

The project is successful at v0.1 when:

1.  A sample iOS Simulator or physical-device app can remain running.
2.  An eligible Swift function/method implementation can be edited.
3.  Saving causes an automated patch build.
4.  The patch is loaded into the existing process.
5.  The next invocation executes the new implementation.
6.  Existing application state remains intact.
7.  A stored-property layout change is detected/rejected.
8.  The same demo works for at least one `struct` method and one `class`
    method.

## 15. Milestones

### M0 --- Research spike

Complete on the macOS host and on an arm64 iOS Simulator (iOS 27.0)
with Xcode 27.0 Beta 4 / Swift 6.4. All 24 cases pass on both. The full
matrix and method are in `DESIGN.md` Appendix A.

-   [x] Top-level function.
-   [x] Class method.
-   [x] Struct method.
-   [x] Mutating struct method.
-   [x] Async method, plus `throws`, `async throws`, `actor`, and
    `@MainActor`.
-   [x] Computed property, `final` method, generic function, protocol
    witness, protocol extension default.
-   [x] Mach-O replacement metadata inspected: `__TEXT,__swift5_replace`
    in the patch, `Tx` replacement keys in the host image.
-   [x] Exact Xcode/Swift version recorded.

Two findings changed the plan:

-   `-enable-testing` is a hard requirement, not a convenience;
-   changing an opaque result type's underlying type is undefined
    behavior that neither the compiler nor the loader flags, and that
    sometimes produces the correct answer.

Implicit dynamic also turned out not to cover `@inlinable`,
`@_transparent`, `private`, or `fileprivate`, but each of those is
rejected at compile time, so the pipeline fails closed there. The last two
were later covered by adding `-enable-private-imports` to the build, which
this spike did not try.

One result differs by platform. The opaque result type change returns
the new value on the macOS host and crashes on the Simulator, from
identical source. That is consistent with it being undefined rather than
merely wrong, and it means the crash lands in exactly the environment
this product targets.

The matrix is checked in as `fixtures/`, runnable with
`fixtures/run.sh [--platform simulator]`.

The already-suspended-task case is covered too. A call suspended at an
`await` before the patch finishes the old implementation after it resumes;
a call started after the patch enters the replacement. This is measured on
the macOS host and iOS Simulator, and across Swift 6.2.3 through 6.4 on the
host.

### M1 --- Manual patch PoC

Complete. `examples/CounterApp` is a SwiftUI iOS Simulator app whose method
bodies are replaced while it keeps running.

-   [x] Sample app built with Debug instrumentation.
-   [x] Hand-authored replacement source.
-   [x] Patch compiled and loaded as a Mach-O image.
-   [x] Patch loaded into the live process.
-   [x] State-preserving replacement demonstrated: the launch-time session
    token is unchanged across two patch generations while the patched
    methods produce new output.

Patch compilation measures 250--500 ms for this app, which is the first
real input to the section 10 latency targets.

Two implementation notes came out of it. Patches link against the
application binary with `-bundle_loader` rather than
`-undefined dynamic_lookup`, which moves an unresolvable replacement key
from a `dlopen` failure to a LINK failure and avoids a deprecated
Simulator linker flag. And `build.sh --release` asserts that a Release
build exports no replacement keys and contains no runtime, which is the
section 12 isolation requirement made executable.

### M2 --- Automated local loop

Complete. Saving a method body in `examples/CounterApp/Sources/Cart.swift`
while `swift-ember watch` is running changes the running app.

-   [x] File watcher.
-   [x] Build-command capture, as a manifest the application's build emits.
-   [x] Replacement source generation, via SwiftSyntax.
-   [x] Automatic compilation.
-   [x] Runtime communication, over a versioned line protocol on loopback.
-   [x] Automatic loading.
-   [x] CLI diagnostics: `doctor`, `watch`, `status`.

End-to-end latency for a one-declaration change:

``` text
classify                  19 ms
generate                   1 ms
compile                  348 ms
transfer                 111 ms
load                      32 ms
--------------------------------
total                    511 ms
```

Against the section 10 targets: detection and activation are already
inside their long-term budgets, and the 2 s MVP budget for compile plus
load is met with room to spare. Compile dominates at about 68 percent,
which is the number that decides whether sections 14 and 15 are worth
starting. It is a frontend cost on a tiny module, so the persistent
compiler is the more promising of the two; neither should begin before
M5 profiles a real project.

M2 carries a minimal classifier, enough to tell a body-only change from
everything else. Deepening it is M3's job.

### M3 --- Compatibility classifier

Complete. 73 tests across three suites, plus the 24 toolchain fixtures.

-   [x] Detect common layout/signature changes.
-   [x] Fail closed.
-   [x] Fixture suite for supported and unsupported changes.

The suites divide by what they are accountable for:

``` text
fixtures/run.sh          what the Swift toolchain does      24 cases
EmberGenTests           what the classifier decides        49 tests
EmberEndToEndTests      what the generated patch does      16 tests
EmberDaemonTests        what the daemon does under load     8 tests
```

The end-to-end suite is the one M3 was really missing. It takes a real
source edit through the real classifier and generator, compiles the
result, loads it into a live process, and checks the output. A verdict
nobody executes is a guess, and both generator bugs a review found ---
constrained extensions losing their `where` clause, overloads colliding
on one identity --- are the kind that a test on the verdict alone cannot
see.

Writing the exhaustive refusal list against section 19.3 found one more:
reordering two stored properties was classified as no change, because
the map of unsupported declarations is keyed and therefore order-blind.
Storage layout follows declaration order, so that is a real edit, and
answering "nothing changed" is the worst of the available answers.

### M4 --- SwiftUI spike

Complete. The answer changed twice before the unsafe default was understood;
an explicit boundary then made the useful subset safe.

-   [x] Investigate `DebugReplaceableView` and current Xcode behaviour.
-   [x] Determine opaque-result-type constraints.
-   [x] Demonstrate a state-preserving SwiftUI edit. With
    `@ObserveEmber` and an outermost `.emberable()`, a `Text` row became a
    two-child `VStack` in a live `List`; the new tree rendered, the heartbeat
    continued, and the View's `@State` UUID was unchanged.

`View` carries `@_typeEraser(DebugReplaceableView)`, so the opaque ABI of
`some View` is already concrete and the replacement loads and dispatches on a
direct call to `body` --- unlike the undefined behaviour section 12.7
describes for other opaque result types. SwiftUI's generic storage introduces
the separate failure below.

SwiftUI makes that call too --- a replaced body runs when SwiftUI
evaluates that view, and renders. The paragraph that used to stand here
said it never does, and it was reading a body SwiftUI had no reason to
evaluate as a body SwiftUI evaluated and ignored.

An unannotated `body` stays Tier C, for the reason underneath both of those. The
eraser makes the return type concrete and keeps the child in a generic
box; changing the body's concrete type makes the graph downcast that box
to the type it saw first, and the process aborts. Measured on iOS 26 and
later, for a view that is a row of a `List`. Adding `.padding()` is
enough to trigger it.

The opt-in does not attempt to infer that the concrete type stayed equal.
`.emberable()` returns `AnyView` in Debug from the first build onward, so
the `DebugReplaceableView` storage sees the same child type in every
generation. `@ObserveEmber` subscribes the enclosing View to the runtime's
generation event, which makes the replaced getter run even when application
state would not otherwise invalidate it. The source must import
`EmberSwiftUI` unconditionally at top level. Generated patch source first
infers the edited outer call without an expected result type, then assigns the
inferred value to `SwiftUI.AnyView`. A same-spelled imported overload returning
`Self` is therefore selected as it was in the app and rejected before load,
rather than being hidden by contextual overload selection. The daemon reserves
`emberable` across watched files in the same module to protect the running
generation, because those declarations are not visible from the patch module.
In Release the modifier returns
`Self` and the observer has no storage.

`DESIGN.md` section 13.1 has the measurements and both earlier answers.

One thing the spike fixed along the way: generated patches now carry the
original file's imports. A patched body mentioning `VStack` had been
failing to compile on its own, which would have hit any project the
moment a patched method used a type from an import.

### M5 --- Performance

Complete. `DESIGN.md` section 18.1 has the numbers.

-   [x] Profile every stage separately, compile and link included.
-   [x] Measure how each scales with the size of the application.

The result that matters: **patch latency does not grow with the module
around the edit**. Across modules from 4 to 10,000 declarations a full
build goes from 0.4 s to 50 s while a patch stays between 349 and
352 ms. At the top of that range a reload is 141 times faster than a
build.

One stage does scale, with the file being edited rather than the module:
classification is 18 ms on a 2,000-line file against nothing on a small
one. At 5% of the loop that is tolerable, and only because the daemon is
built optimised --- at `-Onone` the same figure is 244 ms.

Against the section 10 targets, on the 10,000-declaration module:

  Metric                        Target       Measured
  --------------------------- ------------ -----------
  File change detection         \< 100 ms       ~33 ms
  Simple patch compile + load      \< 2 s       352 ms
  Runtime activation            \< 200 ms        27 ms

The long-term targets are 50 ms, 500 ms, and 50 ms. Two of the three are
already met. Detection was the one that was not, being a deliberate
150 ms polling interval rather than a cost --- see FR-3. FSEvents now wakes
that poll early: measured over 30 atomic saves, detection went from a median
of 86 ms (153 ms worst) to 33 ms (36 ms worst), inside the 50 ms long-term
target. The poll still decides what changed, and runs every 2 s as a
backstop while FSEvents is active.

Only after measurement, evaluate:

-   persistent compiler/frontend,
-   object-file caching,
-   LLVM ORC/JITLink,
-   out-of-process JIT linking.

**Evaluated: defer all four.** None was proposed because 350 ms is slow;
all were proposed in case the pipeline scaled badly, and it does not.
`ld` is the largest single item at 38% and is fixed overhead, so
object-file caching would save nothing. `DESIGN.md` section 18.2 has the
reasoning.

One thing the profile did find was worth fixing immediately. The
transfer stage was 105 ms, of which 11 ms was the copy and 94 ms was
launching `simctl` to be told the same container path as last time. It
is cached now, which took the loop from 533 ms to 385 ms, and the same
change fixed a bug: a reinstall moves the app to a new container, and
the daemon had been writing its session file into the old one forever.

### M6 --- Recovery and cross-module atomicity

Complete on the host, with Simulator and device behavior retained behind the
same transport boundary.

-   [x] Optional rebuild-and-relaunch command for Tier C changes.
-   [x] Require both a changed on-disk Mach-O UUID and a different process
    running that rebuilt UUID before adopting a new baseline.
-   [x] Rerun a rebuild when sources change while it is executing.
-   [x] Recheck sources after relaunch, atomically adopt the proven build
    snapshot, and terminate the complete rebuild process group on shutdown.
-   [x] Reset deferred changes, carried declarations, module inventory, and
    patch generations together after recovery.
-   [x] Compile changed modules under their evaluated target-specific flags and
    language-mode contexts, then link their objects into one atomically loaded
    image.
-   [x] End-to-end proof that replacements from two modules activate from one
    image, plus a negative test that a later module compile failure delivers
    nothing.

## 16. Open questions

Answered by the M0 spike, on both the macOS host and an arm64 iOS
Simulator.

2.  Can generated replacement source import the application module
    cleanly for internal declarations?
    **Yes**, via `@testable import <Module>` against an application
    built with `-enable-testing`. Additional build instrumentation is
    required, but it is a supported public build setting rather than a
    private compiler feature.
3.  What metadata must be emitted/registered when loading a replacement
    image?
    A `__TEXT,__swift5_replace` section in the patch, bound to exported
    `Tx` replacement keys in the host image. dyld and the Swift runtime
    handle the rest; no manual registration was needed.
4.  How does dynamic replacement interact with async functions, actors,
    protocol witnesses, and generic specialization?
    `async`, `async throws`, `actor`, `@MainActor`, protocol witnesses
    (direct and existential), protocol extension defaults, and generic
    functions all replace correctly under `-Onone`. Specialization under
    optimization is untested and out of scope for v0.x.
7.  What exact mechanism should be used to load a patch into the
    Simulator process?
    `dlopen` of a patch dylib. Failures surface as a clear
    `symbol not found in flat namespace` diagnostic.
10. How should multiple generations of replacements be retired or
    retained safely?
    Retention is the MVP answer. The most recently loaded generation
    wins with no extra flags; chaining options exist but are not needed.

Still open:

1.  What is the smallest stable subset of Swift declarations that can be
    reliably replaced across supported toolchains?
5.  Which declaration changes can be classified reliably without
    embedding Swift compiler libraries?
6.  Is SourceKit sufficient for change classification, or is compiler
    integration required?
8.  How much latency is linker-related versus Swift frontend-related?
9.  Does JITLink correctly register every Swift-specific Mach-O section
    needed by replacement images for our supported toolchains?
11. The skipped set is measured for one toolchain (`@inlinable`,
    `@_transparent`, `private`, `fileprivate`, `deinit`), but it is
    undocumented. How should the tool track it across toolchains without
    hand-maintaining a list?
12. Answered. Under `-enable-private-imports` a `private` declaration has a
    replacement key like any other and is replaced normally, reached by the
    patch through `@_private(sourceFile:)`. The earlier answer --- carry a
    copy and replace every caller --- worked and was withdrawn: two reviews
    found ten defects in it, every one a consequence of copying rather than
    replacing. DESIGN.md 7.3c has the measurements.
13. Answered for SwiftUI without detecting the underlying type. The opt-in
    fixes the body at `AnyView` before the first generation and the classifier
    requires that boundary on both sides of every edit. Other opaque result
    types remain refused.

## 17. References

-   Swift underscored attributes / `@_dynamicReplacement`:
    https://github.com/swiftlang/swift/blob/main/docs/ReferenceGuides/UnderscoredAttributes.md
-   Swift frontend `-enable-implicit-dynamic`:
    https://github.com/swiftlang/swift/blob/main/include/swift/Option/FrontendOptions.td
-   Swift SIL dynamically replaceable functions:
    https://github.com/swiftlang/swift/blob/main/docs/SIL/FunctionAttributes.md
-   LLVM ORCv2: https://llvm.org/docs/ORCv2.html
-   LLVM JITLink: https://llvm.org/docs/JITLink.html
-   `DebugReplaceableView` (declared in SwiftUICore, re-exported by
    SwiftUI; iOS 26.0+):
    https://developer.apple.com/documentation/swiftui/debugreplaceableview
