# MixedApp

A real `.xcodeproj` whose patches have to read C: the app mixes in an
Objective-C class through a bridging header, and depends on a local package
whose Swift target imports a C target with its own `module.modulemap`.

What a patch's Clang importer needs here, and where it comes from:

| Needed for | Comes from |
| --- | --- |
| `#import "LegacyCounter.h"` in the bridging header | the target's header maps |
| `Vendor/include/ProbeConfig.h` | `HEADER_SEARCH_PATHS`, written relative to the project |
| `Vendor/user headers/Greeting.h` (a space in the path) | `USER_HEADER_SEARCH_PATHS` |
| `PROBE_FLAVOR=2` and `GREETING="hi there"` | `GCC_PREPROCESSOR_DEFINITIONS` |
| `import CBase` in `CoreKitSwift` | `CoreKit/Sources/CBase/include/module.modulemap` |

The headers refuse a definition with the wrong value, so a value that is split
or re-quoted on its way to a patch fails to compile instead of compiling into
something else. The app is Swift 5, so a patch with a regex literal also needs
the `-enable-bare-slash-regex` Xcode adds without listing it.

## Checking it

```sh
examples/MixedApp/check.sh
```

copies the example into a fresh directory under `examples/MixedApp/.build`,
builds the copy for the iOS Simulator, then runs `MixedXcodeProjectTests`
against it: each test edits a function body in the app or the package and
runs the save through swift-ember's own pipeline, from `XcodeProject.resolve`
to a linked patch. The checkout's sources are never edited, and the copy is
removed afterwards. No simulator is needed; the tests stop before delivery.
Everything comes from `xcrun`, so `DEVELOPER_DIR` selects the Xcode.
`scripts/ci.sh --only xcode-patches` runs the same thing.

To watch it for real, boot a Simulator, build and run the app from Xcode, and
start the watcher on both source roots:

```sh
swift-ember watch --project examples/MixedApp/MixedApp.xcodeproj --scheme MixedApp \
                  --sources examples/MixedApp/Sources,examples/MixedApp/CoreKit/Sources
```
