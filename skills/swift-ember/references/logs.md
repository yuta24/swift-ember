# Reading save results

Read save results with `swift-ember wait`, not the log. The background watcher
writes every event as JSON to `.ember/logs/<session>.events.ndjson`. `wait`
reads that file and prints one JSON object per call. The text log at the `log`
path from `start` still holds startup progress, connections, and the full
human-readable blocks.

## Wait for a save

`start --json` prints a `cursor`, such as `"cursor":"81234:5"`. It marks the
last event the watcher had written. Save one coherent edit. Then, in one Bash
call, wait for the result with the same target arguments as `start`:

```sh
swift-ember wait --after '81234:5' --project App.xcodeproj --scheme App \
  --configuration Debug --simulator 'SIMULATOR_UDID' --derived-data-path .build-xcode
```

`wait` returns as soon as the watcher reports the save's outcome, or after 60
seconds (`--timeout <seconds>` changes this). It prints one object:

```json
{"v":1,"type":"wait","outcome":"reloaded","cursor":"81234:9","event":{"type":"reloaded",...},"events":[...]}
```

| Exit | `outcome` | Meaning |
| --- | --- | --- |
| 0 | `unchanged` | The saved files in `event.paths` have nothing to apply. |
| 0 | `reloaded` | The runtime loaded the patch. Read `event` as described under Applied. |
| 0 | `rebuilt` | An opted-in automatic rebuild relaunched the app with the edit built in. |
| 2 | `rebuild_required`, `rebuild_failed` | The edit needs a build. See Rejected. |
| 3 | `error`, `session_uncertain` | The patch was refused or the process can no longer be described. See Rejected. |
| 4 | `timed_out` | No outcome yet. Run `wait` again with the returned `cursor`. |
| 5 | `not_running` | No watcher for these target arguments, or it stopped and nothing replaced it. A `reason` means the watcher predates the event file: stop and start it. |

Pass the returned `cursor` to the next `wait`. `events` lists what the watcher
said before the outcome, such as warnings, a disconnect, `process_restarted`,
or `rebuild_started`.
When the watcher is replaced, for example by the `xcode start` Build
post-action after a build, `wait` keeps waiting and reads the new watcher from
its first event, so the cursor stays valid. A failed source scan appears in
`events` and does not end the wait; the watcher retries it.

Without `--after`, `wait` starts from the latest event when it runs. That
misses a result written before the call, so do not use it after saving.

For `unchanged`, the watcher compares the saved files with its last applied
sources without checking whether the app is running. `event.pending` lists
unapplied sources in other modules after a failure or an unused addition.
Each module retries its sources on its next save. If `event.at` predates
your save, wait again with the returned cursor.

A comment-only save can time out when the same module has an unused addition
pending. Other causes include skipped writes, unwatched files and test-only
saves. Rewriting identical text can trigger an event when file metadata changes.

## App relaunched

A `process_restarted` event means the app was relaunched while the watcher
kept running. The new process starts from the build, so the edits reloaded
into the previous one are not in it. Its `paths` are the sources that still
differ from the build. Nothing is reloaded until the next save in the same
module, which applies them together with that save's change: save one of
those files again, even unchanged, and wait for `reloaded`. The text log
prints `relaunched  pid … (was pid …)` and the same paths.

On a physical device the watcher notices the relaunch only at its next status
check, up to about 10 seconds later. Before that check, saving the same text
can return `unchanged` because the watcher still compares it with the previous
process's sources. If that happens, wait for `process_restarted`, then save
a pending file in the same module again.

## Applied

A `reloaded` event names the replaced declarations in `declarations`, with the
generation in `generation` and stage timings in `timings`. The text log shows
the same as `hot reloaded <count> declaration(s) in <ms> ms  (g<number>)`.
Match the names to the edit. An acknowledgement means the image was loaded.
Then read the fields that qualify it:

- `carried`: helpers or new declarations the patch brought along.
- `verified: false`: the runtime could not confirm the replacements, so
  confirm the behavior directly.
- `refreshed`: what the runtime redrew so the edit shows.
- `oneShot`: methods that already ran. For `scope: "instance"`, recreate the
  affected controller. For `scope: "process"`, build and relaunch.

## Rejected or rebuild required

The event carries `stage`, `subject`, `reason`, `recovery`, and sometimes a
`suggestion`. The text log prints the same block, starting with the stage and
subject. The reason can span multiple lines.

| Stage | Where to look |
| --- | --- |
| `[WATCH]` | Source scanning, file removal, or a startup or build-baseline problem |
| `[CLASSIFY]` | Source ownership and edits that cannot preserve the running program's structure |
| `[GENERATE]`, `[COMPILE]`, `[LINK]` | Patch source generation, compiler diagnostics, or linking |
| `[TRANSFER]`, `[LOAD]` | Delivery or loading the image into the running app |
| `[REGISTER]`, `[VERIFY]` | Runtime evidence for replacements and verification |

Use `recovery` to choose the next step: `editAndRetry` means fix the source
and save again, `rebuild` a new Debug build and relaunch, `configure` the
project setup, `restart` a fresh app process, `reconnect` a device the change
never reached, and `retry` waiting for source writes to finish.

When a source scan fails with `retry`, the watcher prints that it will retry
automatically and omits the `Action:` line. For other failures, read the
`Action:` line for recovery steps. `fix the source and save again.` covers
recoverable errors such as Swift compiler diagnostics.
`full rebuild required.` calls for a new Debug build and relaunch.
`fix the project configuration.` calls for checking target membership and setup.
`restart the app.` or `Not patching: this process cannot be described any more.`
calls for a fresh app process. If the build changed, restart the watcher as well.
`reconnect the device and unlock it, then bring the app to the foreground. If
the app was deleted, install and launch it again. A change that was not
delivered is sent with the next edit; if the watcher has stopped, start it
again.` calls for reconnecting the device. The app's process was not touched,
so it does not need a restart. The next edit saved in the same module also
sends the change that was not delivered.
If a command prints `wait for source writes to finish and retry the command.`,
run it again once the source tree is stable.

For a `[COMPILE]` import failure, run `swift-ember doctor` against the same
Debug build and source roots. **Patch imports** shows the module and compiler
error. For a missing header, add its search root to `HEADER_SEARCH_PATHS`.
For `module 'X' not found`, add `-Xcc -fmodule-map-file=<path/to/X.modulemap>`
to `OTHER_SWIFT_FLAGS`. For a local package, use the Swift target's
`swiftSettings` in `Package.swift` instead. Add
`.unsafeFlags(["-Xcc", "-I<absolute include directory>"], .when(configuration: .debug))`
or substitute `-fmodule-map-file=<absolute map path>` for the include flag.
A Swift package's header can need its module map as well. swift-ember already
retries once with the `-I` and `-fmodule-map-file` arguments in the target's
`*-common-args.resp`, under
`<DerivedData>/Build/Intermediates.noindex/<Project>.build/<Configuration>-<platform>/<Target>.build/Objects-normal/<arch>/`;
the arguments a fix needs are usually there. A target with no Objective-C or C
source has no such file.
Rebuild, restart the watcher and check again.

Adding a stored property in XcodeApp produces this block.

```text
[CLASSIFY] Cart.swift
something outside a replaceable declaration changed, such as a type's declaration, an import, or a stored property

Action: full rebuild required.
```

With an opted-in rebuild command, the rejection carries `rebuilding: true` and
`wait` keeps waiting for the rebuild's own result: `rebuilt` or
`rebuild_failed`, whose `message` gives the reason. Extend `--timeout` past
the rebuild's usual length, or wait again on `timed_out`.
When an opted-in automatic recovery starts, the log prints
`automatic rebuild requested; running in …`. Wait for
`automatic rebuild complete; watching pid … from a fresh baseline`, or read
`automatic rebuild failed: …` and its reason. A completed rebuild starts a
new baseline for later saves.
