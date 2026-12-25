# Reading save results

Read save results with `swift-ember wait`, not the log. The background watcher
writes every event as JSON to `.ember/logs/<session>.events.ndjson`. `wait`
reads that file and prints one JSON object per save. The text log at the `log`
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
| 0 | `reloaded` | The runtime loaded the patch. Read `event` as described under Applied. |
| 0 | `rebuilt` | An opted-in automatic rebuild relaunched the app with the edit built in. |
| 0 | `unchanged` | A save put a failed or refused file back to the content the app already runs. See Taken back. |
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

A timeout can also mean there was no effective body change, the file is not
watched, or the runtime disconnected. Look for a `disconnected` event in
`events`, and read the last lines of the text log.

## Taken back

When you undo a failed edit, `unchanged` (exit 0) means the reverted files
match the connected app's baseline and the watcher has no deferred sources.
The event lists the files in `paths`. The text log prints one line.

`unchanged  A.swift; the app is already running this content`

A later save of the same content stays silent. Reverting one module of a
failed save retries the rest of that save. Expect `reloaded` or a failure.

If the watcher says a file is outside the selected targets, put each pending
edit in the affected target back to the running app's content and save it.
Each revert repeats the refusal. The next ordinary edit can reload once
all those edits match. Editing a pending change without undoing it keeps
the target waiting. An edit to another module in the same save as a revert
can start waiting too; undo it the same way.

A file linked through another failed save can appear in the refusal.
An existing file can require configuration. A new file can request a
rebuild and start the project's `rebuildCommand` if configured.

If another module has its own failed save, undoing this edit can return
`another failed save is still pending` (`error`, exit 3, `editAndRetry`).
Fix or revert the files named in `event.reason`, then save them.

A disconnected app gives a load error. `session_uncertain` repeats until
a fresh process connects. After a manual rebuild, restart the watcher. Even
without a source manifest, a changed binary UUID invalidates a revert. The
watcher cannot verify edits between the build and startup without that manifest.

On a physical device, quitting the app can leave its last status on disk.
Until a new process updates it, the watcher can return `unchanged` even
while the app is closed.

`wait` can time out (4) if an unused addition remains or deleting a new
file alone clears the refusal. After relaunch, suppose Source1 failed and
Source2 still needs to be reapplied. Reverting Source1 while Source2 is
pending can silently clear Source1's report. If Source2 had no failure
report, reverting it last can also time out even when both files now match
the build.

An unused addition included in a failed target can itself answer
`unchanged` when you undo it last. Older `wait` clients skip `unchanged`
and time out if no other result follows.

## App relaunched

A `process_restarted` event means the app was relaunched while the watcher
kept running. The new process starts from the build, so the edits reloaded
into the previous one are not in it. Its `paths` are the sources that still
differ from the build. Nothing is reloaded until the next save in the same
module, which applies them together with that save's change: save one of
those files again, even unchanged, and wait for `reloaded`. The text log
prints `relaunched  pid … (was pid …)` and the same paths.

On a physical device the watcher notices the relaunch only at its next status
check, up to about 10 seconds later. A save that does not change a file's
content does nothing before then, so wait for `process_restarted` before
saving.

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
project setup, `restart` a fresh app process, and `retry` waiting for source
writes to finish. The text log's `Action:` line says the same. `fix the source and save
again.` covers recoverable errors such as Swift compiler diagnostics.
`full rebuild required.` calls for a new Debug build and relaunch.
`fix the project configuration.` calls for checking target membership and setup.
`restart the app.` or `Not patching: this process cannot be described any more.`
calls for a fresh app process. If the build changed, restart the watcher as well.
`wait for source writes to finish and retry the command.` calls for waiting
until the source tree is stable.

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
