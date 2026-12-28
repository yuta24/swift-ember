# PackageHeadersApp

A real `.xcodeproj` whose bridging header reads Swift package headers. Its
patches compile only if swift-ember passes the package header directories
and module maps the target's own build used, which no build setting reports.

| Needed for | Comes from |
| --- | --- |
| `#import "RemotePackageHeader.h"` in the bridging header | `RemoteKit`, a remote package (`include/`) |
| `#import "LocalPackageHeader.h"` in `AppModel.h` | `Packages/LocalKit`, a local package whose public header directory is `public headers` (a space in the path) |
| `@import LocalObjCModule;` in `AppModel.h` | the module map SwiftPM generates for `LocalObjCModule`, which has none of its own |
| `#import "RemoteTotal.h"` in the bridging header, and `RemoteTotal.c` | the local package's public header, read from C as well |

The app has an Objective-C class, `AppModel`, and a C function,
`remote_total`, so its build leaves one argument file per language its Clang
compiles read, `Objects-normal/<arch>/<hash>-common-args.resp`, which differ
only in flags such as `-fobjc-arc`. A patch's first compile
fails on the bridging header; swift-ember then compiles it once more with
that file's `-I` and `-fmodule-map-file` arguments. The project sets no
`HEADER_SEARCH_PATHS` and no `-fmodule-map-file` of its own.

`Packages/LocalKit` is a plain folder reference in the project, the way
XcodeGen writes a local package, not an `XCLocalSwiftPackageReference`.

## Checking it

```sh
examples/PackageHeadersApp/check.sh
```

copies the example into a fresh directory under
`examples/PackageHeadersApp/.build`, turns `RemoteKit` into a bare git
repository there and points the copy at it with a `file://` URL, so no
network is needed. It builds the copy for the iOS Simulator, then runs
`PackageHeadersProjectTests`, which run saves through swift-ember's own
pipeline, from `XcodeProject.resolve` to a linked patch:

- two saves of a function body, each compiling twice;
- the argument file hidden: the save fails after one compile and the advice
  names `common-args.resp`, as does doctor's import check; with the file
  back, the next save and the import check pass.

The checkout is never edited, and the copy is removed afterwards. No
simulator is needed; the tests stop before delivery. A run whose tests were
skipped fails. `scripts/ci.sh --only xcode-patches` runs it after
`examples/MixedApp/check.sh`.

The project's `RemoteKit` URL is a placeholder that only `check.sh` fills in,
so the project does not resolve when opened directly from the checkout.
