# mac-run

Contract of the `mac-run` command line. Clients (the MCP server, the CLI, CI on the Mac, which calls it over SSH to localhost through `mac-node-dispatch`) are written against this document.


## Overview

`mac-run` runs on the Mac mini and queues Xcode builds and tests for agents on a Linux VM. A client:

1. Syncs sources with rsync into `<root>/workspaces/` and learns the path from `workspace-init`.
2. Calls `mac-run submit`, which returns a job id immediately.
3. Polls `mac-run job` (or streams it with `--follow`) and finally reads `mac-run results`.

The root is `/Volumes/Build/mac-test`. Every path below is relative to it unless it starts with `/`.

Jobs run detached from SSH: submit spawns `mac-run run-job <id>` as a new session leader with its output appended to the job's `log.txt`, so dropping the SSH connection never affects a job. The runner's pid is stored in `runner.pid` in the job directory. launchd is not used because jobs started in its GUI domain cannot access the external build volume (macOS privacy protection), while processes started from an SSH session can.

A client can also drive the app a job built, in an interactive UI session:

1. Builds the app with a `build` or `test` job (see above).
2. Calls `mac-run session-start --target mac|ios|live --app-job <job id>`, which returns a session id immediately, and polls `mac-run session` until the state is `active`.
3. Calls `mac-run ui <action> --session <id>` for each step; most actions return a screenshot.
4. Calls `mac-run session-end`, or lets the session end by itself after 2 minutes without activity or after 20 minutes in total (a [live session](#live-sessions): 15 minutes and 2 hours).

A session is run by a detached keeper process (`mac-run run-session <id>`), started the same way as a job runner, so dropping the SSH connection never affects it. See UI sessions.

### How clients reach it

Clients use SSH with a forced command, `mac-node-dispatch`. It allows exactly these commands:

- `mac-run <subcommand>` with subcommand one of `workspace-init`, `submit`, `job`, `results`, `cancel`, `status`, `session-start`, `session`, `session-end`, `ui`, `workspaces`, `gc`, `drain`, `reap`, `doctor`. `run-job` and `run-session` (internal) and `sims-setup` (local only) are refused.
- `rsync --server ...`, executed through `rrsync` restricted to `<root>/workspaces/`. The rrsync is a copy configured to run Homebrew's rsync 3.5.2 (see `scripts/configure-rrsync.sh`; stock rrsync runs Apple's openrsync, which rejects options Homebrew clients send). It runs with `-no-lock` because rrsync's lock covers the whole workspaces folder and made parallel CI syncs into different workspaces collide; the clients keep syncs into one workspace apart.

`mac-run` is always the executable beside `mac-node-dispatch`; its path is never taken from argv or PATH.

Every command is appended to the dispatch log, `~/Library/Logs/mac-node/dispatch.log` of the dispatching user, as one JSON line with the verdict. A command containing `--text` (typed text) or `--payload` (a push payload) is cut right after the first of them and `<redacted>` is appended, so the secret and every option after it stay out of the log; the command is then shortened to 1024 characters.

Tools on the Mac: Xcode 27.2, Homebrew rsync 3.5.2, and for UI sessions `macui` and AXe (see Tools beside mac-run).

### Output and errors

- Success: exactly one JSON object on stdout, exit 0. Keys are snake_case and sorted; dates are ISO 8601 UTC (`2026-01-31T14:03:09Z`); the object may be pretty-printed over several lines. Parse stdout as a whole. Optional fields are omitted when absent, except the ones documented as `null`.
- `--help` / `<subcommand> --help` print usage to stdout, exit 0 (not JSON).
- Errors: one line `mac-run: <message>` on stderr, nothing on stdout.

| Exit | Meaning |
| --- | --- |
| 0 | Success |
| 64 | Usage error: unknown subcommand or option, missing option or value, option given twice (unless repeatable), wrong number of positional arguments, missing `--kind` for a test |
| 65 | Invalid or unknown input: a bad value (unsafe characters, wrong enum, number out of range), an inconsistent option combination, an unknown job or workspace |
| 70 | Internal failure (disk errors, the runner could not be started, ...) |
| 75 | Busy: trying again later may work. `ui` while the session is still starting (after waiting 20 s), `ui` at once while the session waits in line for its resource, or while another action runs in the session (after waiting 10 s); an AXe call that reports `busy`; `submit` and `session-start` while the Mac is draining; `gc` while another `gc` runs |
| 77 | Refused: `macui` refused to act because the target was not the app under test (wrong process, a point on another app's window, an element of another process) |

`job --follow` is the exception: it exits with the job's exit code (see Outcomes). Exit code 4 is reserved for the client's own "Mac unreachable"; `mac-run` never uses it. The `ssh` client itself exits 255 when the connection fails.

### Value rules

Free-form values are `--scheme`, `--device`, each `--only`, `--workspace-file`, `--project`, `--subdir`, `--branch`, `--source-path`. Each is rejected with exit 65 when it is empty, starts with `-`, or contains NUL, `\n` or `\r`. Additionally:

- `--source-path` must be absolute (start with `/`).
- `--subdir`, `--workspace-file`, `--project` must be relative (no leading `/`) and have no `..` component. If the path already exists in the workspace's `src/`, submit also resolves it (following symlinks) and rejects it if it leaves `src/`. Paths that do not exist yet are only checked syntactically; the runner checks again when it runs.
- Option values are always the next argument, even if it starts with `-`; that is how `--scheme -evil` is reported as a bad value rather than a missing one.
- The same rule applies to the free-form values of the session commands: `--app-job`, `--device`, and for `ui` each `--id`, `--label`, `--url`, `--item` (`--arg`, below, may start with `-`). `--text` (which may also start with `-`) must not be empty or contain NUL, `\n` or `\r`; `--payload` is described under `ui`. Session ids and job ids must have the id syntax (65 otherwise).

## Subcommands

### `workspace-init --source-path <abs> [--branch <name>] [--client agent|ci]`

Creates (or looks up) the workspace for a source directory on the VM. Idempotent: an existing workspace keeps its `created_at`, `last_result` and `source_path`; `last_used_at` is updated, `branch` is replaced when `--branch` is given and `client` is replaced when `--client` is given. A new workspace without `--client` belongs to `agent`. `gc` treats the workspaces of `ci` differently (see `gc`).

Output:

```json
{
  "workspace_id": "1a2b3c4d5e6f7a8b",
  "src_path": "1a2b3c4d5e6f7a8b/src/",
  "meta": { "...": "see meta.json" }
}
```

- `workspace_id` (string): 16 lowercase hex digits.
- `src_path` (string): `<workspace_id>/src/`, relative to the workspaces root, which is the root rrsync is restricted to. Sync to the remote path `<src_path>`, e.g. `rsync -a --delete ./ mac:1a2b3c4d5e6f7a8b/src/`.
- `meta` (object): the workspace's `meta.json` (below).

### `submit`

```
submit --workspace <id> --action build|test --platform macos|ios-sim|mac-catalyst
       [--kind package|unit|ui|hidden-ui|all] [--subdir <rel>]
       [--workspace-file <rel> | --project <rel>] [--scheme S] [--device D]
       [--only <Target[/Class[/method]]>]... [--include-performance]
       [--test-timeout N] [--client agent|ci] [--lock-wait-seconds N]
```

| Option | Required | Default | Constraint |
| --- | --- | --- | --- |
| `--workspace` | yes | | 16 hex digits of an existing workspace, else 65 |
| `--action` | yes | | `build` or `test` |
| `--platform` | yes | | `macos`, `ios-sim` or `mac-catalyst`. `mac-catalyst` builds an app's iOS code to run on the Mac, for a [live session](#live-sessions); it allows `--action build` only (`test` is 65) |
| `--kind` | for `test` | | `package`, `unit`, `ui`, `hidden-ui`, `all`. Rejected (65) for `build`; missing for `test` is a usage error (64) |
| `--subdir` | no | `src/` itself | relative path inside `src/` that is the project (or package) directory |
| `--workspace-file` | no | autodetected | relative to `src/` (not to `--subdir`); mutually exclusive with `--project` |
| `--project` | no | autodetected | relative to `src/` (not to `--subdir`); mutually exclusive with `--workspace-file` |
| `--scheme` | no | autodetected | |
| `--device` | no | `iphone` | only with `--platform ios-sim`, and only used by iOS test jobs. `iphone`, `ipad`, a golden's model name (`iPhone 17`, `iPad (A16)`), or any other model the newest iOS runtime supports, which gets a fresh device instead of a clone of a golden. UDIDs are not accepted. Anything else fails the job with the list of accepted values. See Simulator pool |
| `--only` | no | none | repeatable; `Target`, `Target/Class` or `Target/Class/method`. Overrides what `--kind` would select. A selector that matches no test is not an error: `xcodebuild` skips it, the other selectors still run, and a run in which nothing matches ends passed with 0 tests (measured on macOS). For `hidden-ui` a selector that matches no test ends the job with `error` (see [Hidden UI tests](#hidden-ui-tests)) |
| `--include-performance` | no | off | flag, takes no value |
| `--clean` | no | off | flag, takes no value; for `build` and `test` with every kind. Moves `DerivedData/` to the trash; see Cleaning the build folder |
| `--test-timeout` | no | 300 | whole number 1 to 600: the time limit in seconds of each UI test. Only for `--kind ui`, `hidden-ui` or `all`, else 65 |
| `--client` | no | `agent` | `agent` or `ci` |
| `--lock-wait-seconds` | no | 3600 | whole number 0 to 7200. One budget for all of the job's lock waits, counted from submission (see Resources and locking) |

`--kind hidden-ui` runs a scheme's UI tests against hidden copies of the app, without the desktop, and requires `--platform macos` (else 65); see [Hidden UI tests](#hidden-ui-tests).

`--kind package` tests a Swift package and requires `--platform macos` and none of `--workspace-file`, `--project`, `--scheme`, `--device`, `--only` (all 65). See [Package tests](#package-tests).

#### Package tests

1. Under the `build` lock (state `building`), `swift build --build-tests`. A failure is `build_failed`.
2. Under `package-slot-1` or `package-slot-2` (state `testing`), with `build` released so that other jobs can build, `swift test --skip-build` with the same `--package-path`, `--scratch-path` and `--cache-path`. It passes `--parallel` because SwiftPM writes XCTest results to `--xunit-output` only in parallel mode; Swift Testing results go to `xunit-swift-testing.xml` next to it. Without `--include-performance` it passes `--skip Performance`.
3. A test run without an xunit file is `error` (`swift test produced no results`), and one that counts no tests is `error` (`swift test ran no tests`). Neither is `passed`.

The test run has a limit of 10 minutes. After it `mac-run` kills `swift test`, and the job ends `tests_failed` with `Package tests were stopped after 10 minutes`. A cancel wins over the limit. The compile has the [compile limit](#compile-limit).

`swift test` does not end its test processes when it is killed. As soon as a job of any kind holds its workspace lock, after every package test run and after the test listing of a `hidden-ui` job, `mac-run` [stops](#stopping-processes) each process that has a path inside one of the workspace's scratch folders (`DerivedData/SwiftPM`, `DerivedData/HiddenUI/build`) in its launch arguments. The match is on that path alone, so a shell or a `tail` that names it is stopped too. A process that a test started, with no such path in its arguments, keeps running. When the runner itself is killed or crashes, `cancel` of a `package` or `hidden-ui` job stops them, and so does `reap`, within 10 minutes.

#### Compile limit

Each compile that holds the `build` lock has 5 minutes: `xcodebuild build`, `build-for-testing`, `swift build --build-tests`, and each of the two builds of a `hidden-ui` job. Waiting for the lock does not count. A compile that reaches the limit ends the job `build_failed` with `The build was stopped after 5 minutes. You can submit the job again.` A cancel wins over the limit.

At the limit, on a cancel and when the runner gets SIGTERM, `mac-run` [stops](#stopping-processes) the processes of the build and only then releases the lock (one that cannot be stopped is logged as `Could not stop ...`). The processes of a build are:

- those in the session that the job's runner leads, which includes a process whose parent has ended, such as what a run script started in the background,
- those `xcodebuild` or `swift build` started, directly or through others, remembered from a look every second,
- those with a path inside the workspace's `DerivedData` in their launch arguments or executable. As for tests, a shell or a `tail` that names it counts.

Not found, so left running: a process that made a session of its own, lost its parent within a second (before a look), and names no such path; one that something else started for the build, such as an app a run script opened with `open`; and what is left of a script that keeps starting new processes, which can outlast the three rounds of stopping. A compile that ends in time stops nothing.

`cancel` and `reap` stop what a runner that was killed or died left: the processes in its session and what they started. Between the runner's death and that call, the build goes on although the lock is free. They do it once: the id in `runner.pid` can go to another process once the session is empty, so the file is emptied when nothing is left, and a file written before the last boot is ignored. A `runner.pid` that cannot be read is reported and the other jobs are still handled. When a process survives the sweep, `cancel` still marks the job, and `reap` then skips it.

#### Stopping processes

To stop a process `mac-run` asks it to quit (`terminate()` for an app, SIGTERM otherwise), waits up to 5 s and then kills it with `kill(pid, SIGKILL)`, also an app: a hung test process survives `NSRunningApplication.forceTerminate()`, which still returns true. A process is known by its pid and start time, so one that has taken the id of another is left alone. `mac-run` then waits up to 5 s for the process to go and logs `Stopped <name> (pid <n>), still running from <folder>`, or `Could not stop ...` when it is still there.

#### Memory limit

While a job's tests are listed (`-enumerate-tests`, `swift test list`) and run (`swift test`, `xcodebuild test-without-building`, the test processes of a `hidden-ui` job), `mac-run` reads every second the physical footprint of the job's test processes:

- Those whose executable is in, or whose arguments name a path in, the workspace's scratch folder (package jobs) or its `DerivedData`, the test stage and the app containers of the job's simulator copy (Xcode jobs). In a `hidden-ui` job that is `DerivedData/HiddenUI/build` while the tests are listed, and its `hidden-ui` stage, where every copy and test bundle is, while they run. As above, a shell or a `tail` that names such a path counts.
- Those `xcodebuild` or `swift test` started, directly or through others, except compilers, linkers and Swift's build tools. A unit test bundle without a host app runs on macOS in an `xctest` that names none of those folders.
- In a simulator, the `xctest` processes under the `launchd_sim` of the job's copy, which is what starts them there.
- In a `macos` Xcode job, which holds `mac-desktop`, also `testmanagerd`. Once such a job holds `mac-desktop` and before its tests are listed, a `testmanagerd` that is already over the limit is stopped and logged (`Stopped testmanagerd (pid <n>), over the test memory limit before the tests`), and the job goes on.

The limit is 4 GB for each process; the build phase is not covered.

A process over the limit ends the job: `mac-run` kills `xcodebuild` or `swift test` (a `hidden-ui` run has neither), then the job's test processes (`testmanagerd`, which macOS starts again, only when it is the one over the limit). The outcome is `tests_failed`, with a message such as `swiftpm-testing-helper (pid 86249) held 4.3 GB of memory, over the limit of 4 GB for a test process, and was stopped; the test running was keepsTheSelection()`. The test is named when the log shows one. Nothing is re-run, and results of tests that had passed are not reported. The one exception is the [screen lookup re-run](#screen-lookup-re-run): a process over the limit there still ends the job, and the results reported are the first run's. UI sessions have no memory limit. A `hidden-ui` job keeps the results of the tests that had finished in `summary.json`, and its message names the test whose process or copy it was.

The output of the test listing goes to `enumeration.log` in the results folder.

#### Hidden UI tests

`--kind hidden-ui` runs the UI tests of a scheme against hidden copies of the app ([Live sessions](#live-sessions)), so they neither wait for nor use the desktop, and several run at once. It supports only `com.carrelwriter`; another app ends the job with `error` (exit 70) after the build. It needs `hidden-ui/` and `libInject.dylib` beside `mac-run`, else `error`.

The test sources are compiled unchanged, but not against XCTest's UI automation: a layer installed beside `mac-run` (`hidden-ui/`, sources) declares `XCUIApplication`, `XCUIElement` and the rest, and acts on the copy through the harness. Which checks a copy can stand for is therefore decided by the layer, and `--kind ui` stays the run on the real app.

1. Under the `build` lock (state `building`; each of the two builds has its own [compile limit](#compile-limit)): `build-for-testing` in the workspace's `DerivedData`, as for `--kind ui`, then a SwiftPM package generated in `DerivedData/HiddenUI/package` (built in `DerivedData/HiddenUI/build`): the layer, and for each UI test target of the scheme the `.swift` files that Xcode compiled into it from `src/`, read from the target's `.SwiftFileList` in the intermediates of the configuration folder that this job's app was built into (such as `Debug`); the lists of builds for other platforms in the workspace are not looked at. When that folder holds several lists for a target, as after a sanitizer build or a renamed project, and they name different sources, the job ends with `error` and says to submit with `--clean`. Unchanged files are not rewritten, so the builds are incremental. Sources that use something the layer does not declare end the job `build_failed`, with the compiler's errors naming the client's files.
2. The tests are those `swift test list` names (a listing that takes over 5 minutes is stopped and ends the job with `error`), narrowed by `--only` (`Target`, `Target/Class` or `Target/Class/method`; a selector that matches nothing ends the job with `error`), without names containing `Performance` unless `--include-performance`.
3. The test bundles, and the app once for each copy slot a test may take, under the bundle id `com.carrelwriter.uitest-1` to `-8` (5 to 8 for `shared-slot-1` to `-4`), go to the stage (`<stage>/<workspace-id>/hidden-ui/`), signed as a live session's copy is. `mac-run` then proves the harness on the staged app, once per job, as at the start of a live session (the same proofs and markers). Without the proof no test starts.
4. State `testing`: each test is one `xctest` process with its own copy, started when its test launches the app. A launch without `--fixture=`, `--clean-store` or `--kept-store=` in its arguments is refused, so a copy never opens a real library. Each test holds one [hidden copy slot](#hidden-copy-slots) for its own duration: one of `uitest-slot-1` to `-4`, else one of `shared-slot-1` to `-4` while no live session waits for a slot. A job takes a slot beyond its first running test only while memory pressure is `normal`. Jobs do not wait in a line for slots: a job with no running test asks for one, and jobs with several then give the next free one up. A job that has just given up its last slot lets one poll pass first. A job that could run no test for `--lock-wait-seconds`, counted from when it began to wait for a slot, ends `lock_timeout`.
5. A test's limit is `--test-timeout` (default 300 s). A test that reaches it, a crash, and a process that ends without a report are failures of that test; the job goes on. A copy that [crashed](#live-sessions) fails its test, also when the test did not see the crash. Its whole harness log, with its backtrace, is kept in the results folder as `crash-logs/<test>-<n>.log`.
6. The job ends `tests_failed` when a test failed, else `passed`. Its message always gives all counts, for example `Tests passed: 0 failed, 12 passed, 0 skipped of 12`. A selected test without a result makes the job `error`, as does a copy that was visible or frontmost, after which no further test starts.

A test also fails when it throws an error; when the app ends by itself (a test may quit it with ⌘Q or the Quit item of the app's menu: a clean exit after that is no failure, also when the app first asked in an alert or a save panel and clicks or keys answered it; a crash is one, so is a quit that left an alert or save panel unanswered, and a later `launch()` starts it with the arguments set then; `state` and `wait(for: .notRunning, timeout:)` tell that it ended); when the app asks something in a [dialog that a copy cannot show](#live-sessions), or the test ends with an alert, a save panel or an open panel that nobody answered; when the copy cannot answer a look at its tree or menus, or cuts the tree (deeper than 50 levels); when it queries an element type that a copy's tree never has; and when it sends a key or text, other than Escape or a `cmd` shortcut, while a menu bar menu is open. As in XCUITest, a second `launch()` ends the earlier copy, and typing needs a launched app and keyboard focus. `terminate()` ends the app without telling it, so nothing is saved on quitting, and returns once it has ended, also when another `XCUIApplication()` value launched it; a later `launch()` starts a new copy. What a copy keeps under `--kept-store=<name>` is there for the next one the test launches with that name; its settings are not, because the app empties them. The containers `com.carrelwriter.uitest-N` are used again by later tests and jobs, and only their `tmp` folders are cleaned (see [Old test files](#temporary-files)), so a fixed name can meet data of an earlier test or job: give a name that is unique for the run, for example with a UUID. A test that drives another app (Finder, a browser) or uses `NSWorkspace` needs `--kind ui`. Full screen, `Move & Resize`, dragging a window, alerts, the Spelling panel and open and save panels work as [in a live session](#live-sessions); a file or folder that the test made in the temporary folder reaches the copy when the test types its path. A click on an element that moved after the test looked at it looks it up again, and clicks it only when it has the same type, identifier and label. Of the shortcuts with the Function key only fn-F (full screen) works. As in XCUITest on macOS 26, an alert is listed as a sheet or dialog with the label `alert`, so `alerts` counts none also while one is open. `press(forDuration:thenDragTo:)` fails: on macOS it is a trackpad press, which moves nothing.

**Screenshots.** `screenshot()` of an element gives that element's part of the copy's picture, 2 pixels for each point, also for a window, a sheet and a panel of the app's own. `screenshot()` of the app and of `XCUIScreen.main` gives the whole picture: every window of the copy. As in XCUITest, what lies over the element is in its picture. The test fails for an element that the picture does not show where the tree has it: one that reaches outside the nearest window, sheet or popover that holds it, or outside a scroll view within that (text scrolled partly out of view, for example), a menu, a menu item and the menu bar. It also fails for the app without a window.

What a copy cannot do at all (for example a trackpad press with `press(forDuration:thenDragTo:)`) is a failure whose message says to run the test with `--kind ui`.

**Accessibility audit.** `performAccessibilityAudit(for:_:)` runs Apple's own audit engine, the private `AccessibilityAudit.framework`, inside the copy and on the copy, with no privacy grant. It audits the types the test asks for (`dynamicType` named on its own is a failure: macOS does not audit it); the engine of macOS has contrast, element detection, hit region, element description, action and parent/child. Before it starts, an audit that includes contrast looks at the copy's picture every 0.1 s until it has stayed the same for 0.3 s, so that a fade or another animation has ended; after 2 s it audits a picture that is still changing as it is, and says so among what it did not check. The engine's screenshots are answered from the copy's own drawing, never by the window server; what lies wholly outside the app's windows, as text scrolled out of view, has no picture and so no contrast check, and the test's log names each such place; a place whose picture would be less than 5 pixels high, as of text that barely reaches into a window, is judged on 5 rows, with the rows next to it (the engine never ends on a lower picture); a contrast finding on an element that lies partly outside the windows' picture may be false, and its description ends with `(this text is cut off at the window edge; scroll it into view and check again)`, which the compact description does not carry; text scrolled out of view that still lies within a window is judged on what is drawn at its place. As in XCUITest, each finding that the test's handler does not let through is a failure, and `issue.element` is the element of the copy's tree where the engine names one; a finding whose element is not in the tree fails the test. An audit that cannot run or cannot be trusted fails the test with the reason, and never passes: the framework, a class, a method or a constant is missing (a new macOS may remove them), this macOS has no audit of a type asked for, the engine did not look at the copy, a picture it asked for could not be made or every one lay outside the windows, the contrast was asked for and the engine asked for no picture although the app shows text, a window opened, closed or moved while it ran, the engine ran no checks or counted other findings than it reported, or it did not complete within 60 s (that copy then takes no further audit). The harness log has `HARNESS AUDIT started` and `HARNESS AUDIT ended` around each audit. A live session runs the same audit with [`ui audit`](#ui-action---session-id-options). A copy over its [memory limit](#live-sessions) ends as at any other time.

It finds less than a person would. Do not count on it for hit regions, covered controls, a child that names another parent, text cut off, or text drawn with no element; element detection reads only the pictures of images and buttons. On one screen with planted faults, the real desktop found the same; other screens have not been compared, so `--kind ui` stays that run.

Results: `summary.json`, `build.xcresult`, one log per test in `tests/<Target>-<Class>-<method>.log`, and for each failed test that launched the app the copy's last picture in `attachments/<Target>-<Class>-<method>.png`. There is no `test.xcresult`.

**Rollback.** An older `mac-run` cannot read the record of a `hidden-ui` job. It reads the records of jobs that have not ended, so let every `hidden-ui` job end, or cancel it, before you install an older `mac-run`; after that, `results` for such a job fails there. The containers of `com.carrelwriter.uitest-1` to `-8` stay. For live sessions see the rollback note under [Live sessions](#live-sessions).

A cancel, the end of the job or an error stops the test processes and every process inside the job's `hidden-ui` stage folder, then frees the copy slots and removes the folder. A killed runner leaves the folder until the workspace's next `hidden-ui` job; its test processes and copies end by themselves when the runner is gone. Once the folder is removed, a job that was not cancelled deletes the [old test files](#temporary-files) of the copies. What an unsandboxed test process writes to builder's temp folder is not emptied, unlike in `--kind ui`.

#### Cleaning the build folder

With `--clean` the runner moves `workspaces/<id>/DerivedData` into the mac-test `.trash` right after it takes the workspace lock and before it resolves the project, so nothing builds on the old products. It uses `ConfinedDeletion.moveToTrash` on the mac-test root, not gc's skip-when-locked path, because the job itself holds the lock. The job does not empty the trash: that stays with `gc`, which empties it at the start and the end of every run that is not a dry run, under `gc.lock`, so the space is freed at gc's next run, not by the job. It logs one line, `[mac-run] Clean: moved workspaces/<id>/DerivedData to the trash; gc frees the space`, or `[mac-run] Clean: nothing to move, workspaces/<id>/DerivedData does not exist` when the folder is missing, which is not an error. If the move fails, the job ends with outcome `error` (exit 70) and a message naming the path and the error, and nothing is built. Only `DerivedData/` goes: `src/`, `results/` and the stage on the internal disk stay. Package test jobs (`--kind package`) build into `DerivedData/SwiftPM` (swift test's scratch path), so `--clean` covers them too. `--clean` also removes the app that earlier jobs built in the workspace, so a UI session started with `app_job` naming an earlier job fails to find the app until a build in the workspace succeeds again.

Submit validates, checks that the workspace exists, creates the job (`queued`), and starts the runner process. If starting fails, the job is set to `failed` (outcome `error`, exit code 70, message containing the spawn error) and submit exits 70. While the Mac is draining (see `drain`) submit exits 75 before it creates anything.

Output:

```json
{ "job_id": "20260131-140309-a1b2c3", "workspace_id": "1a2b3c4d5e6f7a8b", "state": "queued" }
```

### `job <id> [--wait-seconds N] [--log-offset N] [--max-log-bytes N]`

| Option | Default | Range |
| --- | --- | --- |
| `--wait-seconds` | 0 | 0 to 60 |
| `--log-offset` | 0 | 0 or more (byte offset into `log.txt`) |
| `--max-log-bytes` | 65536 | 1 to 1048576 |

Reads the job's state. With `--wait-seconds`, it polls every 0.5 s and returns as soon as the state differs from the state at call time or becomes terminal, or when the wait elapses. It then reads the log from `--log-offset`.

Output:

```json
{
  "job_id": "20260131-140309-a1b2c3",
  "state": "testing",
  "message": "Running unit tests",
  "updated_at": "2026-01-31T14:05:00Z",
  "outcome": "tests_failed",
  "exit_code": 1,
  "log": "text of the log from the offset\n",
  "log_offset": 4096,
  "log_truncated": false
}
```

- `state` (string): see Job states. `message` (string): human-readable progress. `updated_at` (date).
- `outcome` (string) and `exit_code` (integer): present only when the state is terminal.
- `log` (string): log text starting at `--log-offset`.
- `log_offset` (integer): pass this as the next `--log-offset`; it is the log size at read time.
- `log_truncated` (bool): true when more than `--max-log-bytes` were available. Then only the last `--max-log-bytes` bytes are returned, starting at a line boundary, and the skipped bytes are not delivered; `log_offset` still points at the end.

A job whose runner died without writing a terminal state is reported as `failed` / outcome `error` / exit 70 with message "Runner exited without finishing" (a freshly queued job gets 30 s for its runner to start).

### `job <id> --follow [--log-offset N]`

Streams the log to stdout as it grows (polled every 1 s). When the job is terminal it prints the rest of the log, writes one line to stderr and exits with the job's exit code:

```
mac-run: job <id> <state>: <outcome> (exit <code>): <message>
```

`<message>` is the job's final message, as `job` reports it (for an `error` job it says why, for example which system dialog is on the desktop); the line ends after `(exit <code>)` when the message is empty.

`--follow` with `--wait-seconds` is a usage error (64). stdout here is raw log text, not JSON. Following only reads; killing the follower (SSH drop, SIGHUP, SIGPIPE) does not affect the job.

### `results <id>`

Output:

```json
{
  "job_id": "20260131-140309-a1b2c3",
  "workspace_id": "1a2b3c4d5e6f7a8b",
  "state": "finished",
  "outcome": "tests_failed",
  "exit_code": 1,
  "message": "Tests failed: 1 of 3",
  "results_directory": "/Volumes/Build/mac-test/workspaces/1a2b3c4d5e6f7a8b/results/20260131-140309-a1b2c3",
  "summary": { "...": "see summary.json" }
}
```

- `workspace_id`: the job's workspace, from its `request.json`; always present.
- `message` (string): the job's `message` from its status, always present. For a terminal job it is the final message, which says why the job ended as it did, so a client need not call `job` for it (for example `A system dialog (UserNotificationCenter) is on builder's desktop ...` for an `error` job); for a job still running it is the progress message.
- `outcome`, `exit_code`: only for terminal jobs. `results_directory` (absolute path): only when the job has a `result.json`.
- `summary`: the job's `summary.json` object, passed through unchanged; `null` while the job is not terminal or if the runner wrote none. A non-terminal job is not an error (exit 0).

### `cancel <id>`

A terminal job is returned unchanged and nothing else happens. Otherwise: create `cancel-requested`, send SIGTERM to the runner's process group (only while its `runner.lock` is held), then wait up to 25 s (polling 0.5 s) for a terminal state. If the job is still not terminal after 20 s and the runner lock is still held, send SIGKILL to the process group once. If the runner is not alive (its `runner.lock` is not held) and the job is still not terminal, `mac-run` writes status `cancelled` (outcome `cancelled`, exit code 5, message "Cancelled before the runner finished") and a `result.json`. When the runner is gone at the end of `cancel`, what is left in its session is stopped (see [Compile limit](#compile-limit)). Then, for a package or `hidden-ui` job, the leftover package test processes of that job's workspace are stopped, unless another job holds the workspace.

Output (the state when the command returns, which may still be non-terminal after 25 s):

```json
{ "job_id": "20260131-140309-a1b2c3", "state": "cancelled", "outcome": "cancelled" }
```

`outcome` is present only for terminal states.

### `status`

Output:

```json
{
  "resources": [
    {
      "name": "build",
      "holder": { "job_id": "20260131-140309-a1b2c3", "client": "agent", "since": "2026-01-31T14:03:20Z" },
      "waiting": [{ "job_id": "20260131-140512-d4e5f6", "client": "ci", "submitted_at": "2026-01-31T14:05:12Z" }]
    },
    { "name": "mac-desktop", "holder": null, "waiting": [] },
    { "name": "sim-slot-1", "holder": null, "waiting": [] },
    { "name": "sim-slot-2", "holder": null, "waiting": [] },
    { "name": "live-slot-1", "holder": null, "waiting": [] },
    { "name": "live-slot-2", "holder": null, "waiting": [] },
    { "name": "live-slot-3", "holder": null, "waiting": [] },
    { "name": "live-slot-4", "holder": null, "waiting": [] },
    { "name": "package-slot-1", "holder": null, "waiting": [] },
    { "name": "package-slot-2", "holder": null, "waiting": [] },
    { "name": "uitest-slot-1", "holder": null, "waiting": [] },
    { "name": "uitest-slot-2", "holder": null, "waiting": [] },
    { "name": "uitest-slot-3", "holder": null, "waiting": [] },
    { "name": "uitest-slot-4", "holder": null, "waiting": [] },
    { "name": "shared-slot-1", "holder": null, "waiting": [] },
    { "name": "shared-slot-2", "holder": null, "waiting": [] },
    { "name": "shared-slot-3", "holder": null, "waiting": [] },
    { "name": "shared-slot-4", "holder": null, "waiting": [] }
  ],
  "jobs": [
    {
      "job_id": "20260131-140309-a1b2c3", "state": "building", "message": "Building",
      "workspace_id": "1a2b3c4d5e6f7a8b", "action": "test", "platform": "macos", "kind": "unit",
      "client": "agent", "submitted_at": "2026-01-31T14:03:09Z"
    }
  ],
  "sessions": [
    {
      "session_id": "20260131-141000-d4e5f6", "target": "ios", "state": "active", "message": "Active",
      "app_bundle_id": "dev.example.app", "resource": "sim-slot-1", "device": "iphone",
      "started_at": "2026-01-31T14:10:12Z", "last_activity_at": "2026-01-31T14:11:40Z",
      "ends_at": "2026-01-31T14:30:12Z"
    }
  ],
  "disk_free_bytes": 999787929600,
  "xcode_version": "Xcode 27.2",
  "wifi": { "rssi_dbm": -25, "noise_dbm": -95, "transmit_rate_mbps": 2401.0 },
  "memory_pressure": "normal",
  "internal_disk_free_bytes": 104000000000,
  "stage_bytes": 700000
}
```

- `resources`: always these eighteen, in this order. `holder` is `null` when free, or when the holder file is unreadable. A holder is `{job_id, client, since}` for a job runner or `{session_id, client, since}` for a UI session keeper, never both ids. `waiting` is always present: the jobs and UI sessions waiting for this resource, next first (the first one may take it next; see Resources and locking), each `{job_id, client, submitted_at}` for a job or `{session_id, client, submitted_at}` for a UI session waiting for its resource (never both ids); empty when nobody waits. Both sim slots list the same line, and so do the two package slots. A live session that waits is in the line of the four live slots and the four shared slots. A client that must also work with an older `mac-run` treats a missing `waiting` as empty.
- `jobs`: non-terminal jobs, oldest first (the queue). `kind` only for test jobs.
- `sessions`: sessions that are not `ended`, oldest first. A session whose keeper is gone is already reported as ended and is therefore not listed (see UI sessions). `resource` is present once the keeper holds its lock; `device` only when `--device` was given at start; `ends_at` only once the session is `active`. `last_activity_at` is `started_at` until the first activity.
- `disk_free_bytes` (integer): space available on the volume of the root.
- `xcode_version` (string or `null`): first line of `/usr/bin/xcodebuild -version`; `null` if it fails.
- `wifi` (object or `null`): signal of the Mac's Wi-Fi interface from CoreWLAN, in dBm and Mbit/s; `null` when there is no Wi-Fi interface or it is not associated.
- `memory_pressure` (string or `null`): the kernel's memory pressure level, read from the sysctl `kern.memorystatus_vm_pressure_level`: `normal` (green), `warning` (yellow) or `critical` (red). `null` when the sysctl cannot be read or reports an unknown level.
- `internal_disk_free_bytes` (integer): space available on the internal disk, read from the volume of the stage root, or of builder's home folder while the stage root does not exist.
- `stage_bytes` (integer): allocated size of all test stages together, not counting the session folders; 0 when there are none (see The test stage).

### `sims-setup`

Local use only, by the installer and developers; dispatch refuses it, so clients cannot run it over SSH. It takes no options. It takes both `sim-slot-1` and `sim-slot-2` and holds them while it works, so run it when no iOS test is running; if a slot is held it exits 70 with `<slot> is in use; run sims-setup when no iOS test is running`. It then creates the golden simulators that are missing and replaces those on an older runtime than the newest iOS runtime (see Simulator pool). Each pool log line goes to stderr as `mac-run: <line>`. Pool errors (for example a device set outside `/Volumes/Build/sims`, or a stuck simulator service) exit 70 with the pool's message.

Output:

```json
{
  "device_set": "/Users/builder/Library/Developer/CoreSimulator/Devices",
  "goldens": [
    {
      "model": "iPhone 17", "name": "mac-node golden iPhone 17", "udid": "6F1B0C2E-0000-0000-0000-000000000000",
      "runtime": "com.apple.CoreSimulator.SimRuntime.iOS-27-2", "change": "created"
    }
  ]
}
```

- `device_set` (string): the device set directory the pool uses.
- `goldens`: one entry per golden, iPhone first. `change` is `created` (it did not exist), `unchanged` (it already exists on the newest runtime) or `replaced` (it was on an older runtime and was deleted and created again).

### `session-start --target mac|ios|live --app-job <job id> [--device D] [--driver xctest|macui] [--fixture <name>] [--keyboard-navigation true|false] [--client agent|ci]`

| Option | Required | Default | Constraint |
| --- | --- | --- | --- |
| `--target` | yes | | `mac`, `ios` or `live` (see [Live sessions](#live-sessions)). Agents and `mac-test` output call `mac` `desktop`; the VM translates, and `mac-run` knows only `mac`. `live` accepts only an app with bundle id `com.carrelwriter` or `com.carrelwriter.trial.<name>` (65 otherwise; see [Trial builds](#live-sessions)) |
| `--app-job` | yes | | id of a job that built the app (below) |
| `--device` | no | `iphone` | only with `--target ios` (65 otherwise); same values as `submit --device` |
| `--driver` | no | `xctest` | `xctest` or `macui`; only with `--target mac` (65 otherwise). What carries out the session's UI actions (see [The XCTest driver](#the-xctest-driver)). `xctest` needs no privacy grant. `macui` is the fallback and needs macui's Accessibility and Screen Recording grants |
| `--fixture` | no | empty store | only with `--target live` (65 otherwise): the name of the app's prepared data. A letter or digit, then letters, digits, `.`, `_`, `-` |
| `--keyboard-navigation` | no | `false` | `true` or `false`. `true` needs `--target live` and a `macos` job (65 otherwise, also for a light iPhone copy): see [Keyboard navigation](#live-sessions) |
| `--client` | no | `agent` | `agent` or `ci` |

The app job must be terminal with outcome `passed`, or `tests_failed` for a test job of kind `unit`, `ui` or `all` (a failed test run still builds the app). A `package` test job builds no app and is refused. Its platform must match the target: `macos` for `mac`, `macos` or `mac-catalyst` for `live`, `ios-sim` for `ios`. Anything else is 65 with a message saying what is wrong. The app is the one the job's workspace last built (see UI sessions, The app); no app there is 65 `No app in <dir>; build it with mac_build first`.

While the Mac is draining (see `drain`) session-start exits 75 before it looks at the job. Otherwise it sweeps dead sessions (see UI sessions), creates the session as `starting`, starts the keeper and returns at once. It does not wait for the keeper: whether the resource could be taken and the app launched is learned by polling `session`. If the keeper cannot be started the session is set to `ended` / `start_failed` and session-start exits 70.

Output:

```json
{ "session_id": "20260131-141000-d4e5f6", "state": "starting", "target": "ios" }
```

### `session <id> [--wait-seconds N]`

`--wait-seconds` is 0 to 60 (default 0). It returns as soon as the state differs from the state at call time or is `ended`, or when the wait elapses, polling every 0.5 s. An unknown id is 65. Every poll of a `waiting` session touches its `activity` file, which keeps its place in the line (see UI sessions, Locks); polls of other states do not.

Output:

```json
{
  "session_id": "20260131-141000-d4e5f6",
  "state": "active",
  "message": "Active",
  "updated_at": "2026-01-31T14:10:12Z",
  "started_at": "2026-01-31T14:10:12Z",
  "ends_at": "2026-01-31T14:30:12Z",
  "target": "ios",
  "resource": "sim-slot-1",
  "app": { "path": "/Volumes/Build/mac-test/workspaces/1a2b3c4d5e6f7a8b/DerivedData/Build/Products/Debug-iphonesimulator/App.app", "bundle_id": "dev.example.app", "executable_name": "App" },
  "simulator": { "udid": "6F1B0C2E-0000-0000-0000-000000000001", "name": "mac-node copy sim-slot-1 session 20260131-141000-d4e5f6", "model": "iPhone 17" },
  "last_activity_at": "2026-01-31T14:11:40Z"
}
```

- `state`: `starting`, `waiting`, `active`, `ending` or `ended`. `message`: human-readable progress; for an ended session it says why.
- `end_reason`: only when `ended`: `ended_by_client`, `idle`, `time_limit`, `start_failed`, `keeper_died` or `app_exited` (live only).
- `waiting_for`: only while `waiting`: the names of the locks the session waits for (`["mac-desktop"]`, `["sim-slot-1", "sim-slot-2"]`, or `live-slot-1` to `live-slot-4` and `shared-slot-1` to `shared-slot-4`).
- `started_at`: the time the session was created while `starting` or `waiting`, then the time it became `active`. `ends_at`: `started_at` plus 20 minutes (live: 2 hours), only once active.
- `driver`: macOS only: `xctest` or `macui`, as chosen at `session-start`. Absent for an iOS session.
- `resource`: `mac-desktop`, `sim-slot-<n>`, `live-slot-<n>` or `shared-slot-<n>`, once taken. `app.pid`: `mac` and `live` only, while the app runs. `app.path` is a real path (symlinks resolved).
- `simulator`: iOS only, once the copy exists. `home_generation`: macOS only, the `n` of the app data directory `home-<n>` in use.
- `last_activity_at`: the time of the last activity; `started_at` when there was none yet.

### `session-end <id>`

An ended session is returned unchanged (if it only looks ended because its keeper died, the stored state is corrected first, and the app is stopped when it is certainly the session's: see UI sessions, Dead sessions). Otherwise: create `end-requested`, send SIGTERM to the keeper's process group (only while `session.lock` is held), then wait up to 25 s (polling 0.5 s) for `ended`, recording `keeper_died` meanwhile if the keeper is gone without having written the end. The keeper then tears the session down and records `ended_by_client`. Output is the `session` output as it is when the command returns, which may still be `ending` after 25 s.

### `ui <action> --session <id> [options]`

Acts on the app of an active session. Every call, in this order:

1. The session must exist (else 65). `waiting`: counts as a poll (touches `activity`), then exits 75 at once with the place message and ` To stay in line, call again within 120 s.`. `starting`: waits up to 20 s for `active`, then exits 75 `Session <id> is still starting`. `ending`: 65 `Session <id> is ending`. `ended`: 65 `Session <id> ended: <end_reason>` (for `app_exited` followed by the session's message in brackets).
2. Takes the session's `action.lock`, waiting up to 10 s: only one action runs at a time. Otherwise exit 75 `Another action is running in session <id>`.
3. Counts as activity (so does the end of the call).
4. Runs the action; then, for every action marked below, takes a screenshot.
5. Prints one JSON object.

A [live session](#live-sessions) takes only `launch`, `terminate`, `screenshot`, `tree`, `logs`, `tap`, `type`, `key`, `wait-for`, `menu-select`, `hover`, `menu-list`, `scroll`, `drag`, `window-resize`, `audit` and `appearance`; every other action (`reset` and the iOS-only ones) is 65 `<action> is not supported in a live app; end the session and start a new one, with target desktop if you need this action`. In a live session `launch` and `terminate` are carried out by the keeper, and `launch --arg` takes fewer values (see [Quit and start again](#live-sessions)).

Four things work in live sessions only. A `mac` or `ios` session answers 65 (`hover is for target live only`, `audit is for target live only`, `tap --button right, --count 2 and --modifier are for target live only`):

| Action | Options | What it does | Screenshot |
| --- | --- | --- | --- |
| `tap` | `[--button left\|right] [--count 1\|2] [--modifier M]...` with a target | Right-click, double-click, a left click with modifier keys held (`--modifier` with `--button right` is 64). Without them `tap` is unchanged | yes |
| `hover` | a target | Moves the copy's pointer there and leaves it, so that hover effects show | yes |
| `menu-list` | `[--item A]...` (up to 6) | `menu`: the items of that submenu of the open menu or of that menu bar menu; without `--item` the open menu's (context menu, pull-down or pop-up list), or the menu bar's titles when none is open. Each item: `title`, `enabled`, `checked`, `shortcut` (only when it has one), `has_submenu`, `available` | no |
| `audit` | | Apple's [accessibility audit](#hidden-ui-tests) of the app as it is shown, all six types of macOS. `findings`: each with `type`, `text`, `element` (its identifier, only when it has one) and `frame` (screenshot pixels, only when the engine names an element); `skipped`: what could not be checked, in words. An audit that did not run is an error, never an empty `findings`. Up to 70 s | no |

The macOS column below describes both drivers where they agree; where they differ, see [What each action does under each driver](#what-each-action-does-under-each-driver).

Option values are validated before anything runs (the rules in Value rules). Pid, bundle id, app path, executable and simulator udid are never taken from options; they come from the session's state. A target is exactly one of `--id <identifier>`, `--label <text>` (both match the accessibility identifier or label exactly; no match or several matches is 65) or `--x N --y N` (screenshot pixels, 0 to 10000; see Screenshots).

| Action | Options | macOS | iOS | Screenshot |
| --- | --- | --- | --- | --- |
| `launch` | `[--arg A]...`, live also `[--keyboard-navigation true\|false]` (`true` elsewhere is 65) | Terminates the app if it runs, starts it again with these arguments, in the same data home | `simctl launch --terminate-running-process` with the arguments | yes |
| `terminate` | | Terminates the app | `simctl terminate` | yes (macOS: none, there is no window) |
| `reset` | | Terminates the app, switches to a new, empty home directory, launches. It does not clear the container of a sandboxed app (see [The macOS data home](#the-macos-data-home)) | Erases the whole simulator copy (all its apps and settings), installs the app again, launches | yes |
| `screenshot` | | Screenshot only | Screenshot only | yes |
| `tree` | `[--max-depth 1..50]` | The app's accessibility tree, frames in screenshot pixels | The simulator's accessibility tree, cut at the depth | no |
| `logs` | `[--max-bytes 1..262144]` | See UI sessions, Logs | same | no |
| `tap` | target | `--id`/`--label`: presses the element (`AXPress`; an element without a press action is clicked at its centre). `--x/--y`: clicks there | `--id`/`--label`/pixel: a tap | yes |
| `type` | `--text T` | Types into the app | Types into the focused field | yes |
| `key` | `--key K [--modifier M]...` | Presses the key (with modifiers) in the app | Presses the key; with modifiers a key combination | yes |
| `drag` | source `--from-id I`, `--from-label L` or `--from-x N --from-y N`; target `--to-id I`, `--to-label L` or `--to-x N --to-y N`; `[--modifier M]...`; `[--hold-seconds 0..5]` (0.5) | Presses at the source, moves to the target, rests on it for `--hold-seconds`, releases, with the modifier keys held. Starts a real AppKit drag session (SwiftUI `.onDrag`/`.onDrop`, `NSDraggingSource`). `xctest` driver and [live sessions](#live-sessions) only: under `macui` it is 65 (see below). An element end is its centre | 65 `drag is macOS only` | yes |
| `scroll` | `--direction up\|down\|left\|right [--amount 1..20] [--x N --y N]` | Scrolls with the mouse wheel (5 lines per amount) at the point, default the middle of the main window | Scrolls the whole screen by 0.05 of its size per amount (at most 0.95); `--x`/`--y` is 65 | yes |
| `swipe` | `--direction D` or `--from-x --from-y --to-x --to-y` | iOS only: 65 `swipe is iOS only; use scroll` | A direction swipes from the opposite screen edge (up starts at the bottom edge); or from point to point | yes |
| `wait-for` | `--id I` or `--label L`, `[--timeout-seconds 1..30]` (10), `[--gone]` | Reads the tree every 0.5 s until exactly one element matches (with `--gone`: none matches); 65 on timeout | same | yes |
| `menu-select` | `--item A [--item B]...` (1 to 6) | Presses the item reached through the app's menu bar by these titles | 65 `menu-select is macOS only` | yes |
| `window-resize` | `--width N --height N` (200 to 4000) | Sets the size of the focused (else main) window in points | 65 macOS only | yes |
| `open-url` | `--url U` (at most 2048 characters, with a scheme) | 65 iOS only | `simctl openurl` | yes |
| `set-location` | `--latitude -90..90 --longitude -180..180` | 65 iOS only | `simctl location set` | yes |
| `push` | `--payload <JSON object>` (at most 4096 bytes) | 65 iOS only | Writes the payload to `push.json`, sends it to the app with `simctl push` and removes the file again, also when the push fails | yes |
| `grant` | `--service S` | 65 iOS only | `simctl privacy grant` for the app | yes |
| `device` | `--action home\|lock\|siri` | 65 iOS only | Presses that hardware button | yes |
| `appearance` | `--mode light\|dark` | iOS and live only: exit 65 in a desktop session, because a macOS app follows the system appearance, which builder's desktop shares and mac-node does not change (the app can read a launch argument and set its own). In a live app see [Live sessions](#live-sessions) | `simctl ui appearance`; live: the harness in the copy | yes |

- `--service` is one of `all`, `calendar`, `contacts-limited`, `contacts`, `location`, `location-always`, `photos-add`, `photos`, `media-library`, `microphone`, `motion`, `reminders`, `siri`.
- `--key` is one of `return`, `escape`, `tab`, `space`, `delete`, `forward-delete`, `up`, `down`, `left`, `right`, `home`, `end`, `page-up`, `page-down`, `equal`, `minus`, `comma`, `period`, `slash`, `left-bracket`, `right-bracket`, `semicolon`, `quote`, `backslash`, `grave`, `a` to `z`, `0` to `9`; `--modifier` (repeatable) is `cmd`, `shift`, `option` or `control`.
- `drag` takes a source and a target, each exactly one of an id, a label or an `x`/`y` pair (`--from-*` and `--to-*`; none, two kinds or half a pair is 64). `--hold-seconds` is a number from 0 to 5, default 0.5. Pixels are screenshot pixels, as for `tap`, and refer to the latest screenshot's area, so only an id or label end can reach another window of the app. A refused end or path is 77 and a drag that would take too long is 65, with nothing moved (see the driver table below).
- `--text` must not be empty and must not contain NUL or line breaks; press `return` with `key` instead. It may start with `-`. Typed text never travels as an argument: it is written to `type.txt` in the session's internal folder, which the driver of the session reads; the file is readable by the owner only, exists for the length of the call and is removed on every path.
- `launch --arg` values are passed to the app and may start with `-`; they may not be empty or contain NUL or line breaks. A live session takes only `--name` or `--name=value` and refuses some names (65, see [Quit and start again](#live-sessions)).
- On macOS an action that needs the app to run (every target-bound one) fails with 65 `The app of this session is not running; launch it first` after `terminate`. `launch`, `terminate`, `reset`, `screenshot` and `logs` still work (a screenshot is then omitted).
- Exit codes of the tools become mac-run's. XCTest driver: its exit codes 65 and 77 stay 65 and 77; every other code it sends, no answer in time and a broken connection are 70, with the driver's message and the advice to use `macui` (see [The XCTest driver](#the-xctest-driver)). `macui` 65 and 77 stay 65 and 77; a missing permission (macui 69) is 70 with macui's first line (which names the permission), `; ` and the owner step of session start (remove the old `macui` entries, add the `macui` beside `mac-run` again); every other macui failure is 70 with macui's message; AXe `elementNotFound` and `ambiguousElement` are 65, `busy` is 75, everything else is 70.

Output: one object with `session_id`, `action` and the action's result. Interaction actions and `screenshot` add `screenshot`; `tree` adds `tree` (nodes `{role, subrole?, identifier?, label?, value?, frame: {x, y, width, height}, enabled, focused?, children}`; `focused` is `true` on the one element with the keyboard focus and absent elsewhere. Only a live app's tree has it (not a desktop or iOS session; not checked in a light iPhone copy); when the focus is on something the tree does not list, no node has it), `coordinate_space` (`screenshot_pixels`) and `scale` (as in `screenshot`): every frame is in the pixels of the latest screenshot, the space `tap`, `scroll` and `swipe` take, so the centre of a frame can be tapped as it is (macOS: relative to the capture area, times `scale`; iOS: screen points times `scale`); macOS `tree` is refused (77) when the app has no window on screen; `logs` adds `logs` (string) and `truncated` (bool: more output is waiting). A live `launch` adds `data` (`kept` or `new`); a live `launch` or `terminate` adds `note` (string) when the app had to be killed. A live session's `screenshot` adds `cursor` (string), the shape of the [cursor in the picture](#the-cursor-in-pictures).

```json
{
  "session_id": "20260131-141000-d4e5f6",
  "action": "tap",
  "screenshot": { "mime_type": "image/jpeg", "data": "<base64>", "width": 402, "height": 874, "scale": 1.0 }
}
```

#### What each action does under each driver

`launch`, `terminate`, `reset`, `logs` and `wait-for`'s polling work the same under both drivers: `mac-run` starts and stops the app with `macui launch` and `macui terminate` (which need no privacy grant), keeps the logs and reads the tree itself. The geometry is shared too: a screenshot is one image pixel per point (see Screenshots), and every `x`/`y` is converted to window points by `mac-run` before it reaches either driver. The app-bound actions differ:

| Action | `xctest` (default) | `macui` |
| --- | --- | --- |
| `screenshot` | The [capture area](macui.md#commands), cut out of `XCUIScreen.main.screenshot()`: a PNG at the screen's pixel density, scaled down to the screenshot geometry. It is a crop of the screen, not an image of the windows themselves, so a window or a notification banner in front of the app shows in it | The window itself (ScreenCaptureKit), without what lies in front of it |
| `tree` | The snapshot of the app (`XCUIApplication.snapshot()`), in `macui`'s node shape (see [the driver's tree](xcdriver.md#tree)). `window` is the capture area's frame from the window list. Popovers of the app that the full snapshot does not hold are added as extra roots. `--max-depth` cuts the tree | The accessibility tree through the Accessibility API |
| `tap --id/--label` | Finds the element in the snapshot (exactly one match, else 65) and clicks its centre with a real mouse click, after the point checks below | Presses the element with `AXPress`; an element without a press action is clicked at its centre |
| `tap --x --y` | Clicks the window point with a real mouse click, after the point checks below | Clicks the window point |
| `type` | Keyboard events to the app (`typeText`); the app must have the focus, so tap the field first | Keyboard events posted to the app's pid |
| `key` | `typeKey` with the key and its modifiers | Posts the key |
| `scroll` | A scroll-wheel gesture at the point, default the middle of the main window | Mouse-wheel events at the point (5 lines per amount) |
| `drag` | A click-then-drag gesture (`XCUICoordinate.click(forDuration:thenDragTo:withVelocity:thenHoldForDuration:)`: 0.5 s press, 100 points per second, then the hold), inside `perform(withKeyModifiers:)` when modifiers are given. Both ends, and the straight path between them, are checked before anything moves; see [Drag](xcdriver.md#drag) | 65 `drag needs the XCTest driver`: `macui` has no drag. End the session and start a new one with the default driver |
| `menu-select` | Opens the menu bar items in turn and clicks the last; an item that does not appear is 65 | Presses the items through the Accessibility API |
| `window-resize` | A drag of the window's bottom right corner, repeated until the window has the size or the attempts are used; a window that fell short is 65, naming both sizes (see [Resize](xcdriver.md#resize)) | Sets the size through the Accessibility API |

The XCTest driver checks, before every command, that the process with the recorded pid is the app, and before a click, and before both ends of a drag, that the point lies on the app's window and under no notification banner. A check that fails is exit 77 and never clicks. A drag also refuses an end under another app's window, the Dock or the menu bar, an end within 8 points of the screen edge, a path over another app's window (the Automation Mode overlay, `AutomationModeUI`, that XCUITest keeps on screen does not count as one), and (65) a drag that would take over 20 s. The checks and their messages are in [xcdriver.md](xcdriver.md#identity-point-and-banner-checks).

### `workspaces`

Read-only. It takes no options and lists every workspace folder whose `meta.json` can be read, in id order. A workspace whose meta cannot be read (for example while it is being created) is left out and named in a line on stderr.

```json
{
  "workspaces": [
    {
      "workspace_id": "1a2b3c4d5e6f7a8b", "source_path": "/home/agent/app", "client": "agent",
      "branch": "main", "last_used_at": "2026-01-31T14:03:09Z"
    }
  ]
}
```

`client` is `agent` when the workspace's `meta.json` has none. `branch` is omitted when absent.

### `gc [--dry-run] [--nightly | --weekly] [--gone-workspace <id>]...`

Deletes what the Mac no longer needs, so the volume keeps its free space. The VM runs it on a schedule (see below); an agent can also call it. All deletion goes through one routine (see The confined delete routine), under the mac-test root and, for test stages, the stage root.

| Option | Meaning |
| --- | --- |
| `--dry-run` | Plans and reports; changes nothing (see Dry run) |
| `--nightly` | The regular rules plus the nightly wipe. Exclusive with `--weekly` (64) |
| `--weekly` | The regular rules plus the weekly wipe and reports. Exclusive with `--nightly` (64) |
| `--gone-workspace <id>` | Repeatable. A workspace whose source directory no longer exists on the client. Each value must be 16 lowercase hex digits (65, naming the value, otherwise) |

Without `--nightly` and `--weekly` the schedule is `regular`.

#### Rules

The regular rules run on every schedule, in this order:

1. `gone-workspace`: delete each workspace named by `--gone-workspace`. It is re-checked first: the id must be an existing folder directly under `workspaces/` (not a link) and its client must not be `ci`; otherwise the action is a `skip` with the reason.
2. `stale-workspace`: delete workspaces whose `last_used_at` is more than 7 days old. A workspace without a readable `meta.json` is never judged stale.
3. `old-results`: in each remaining workspace keep the newest 5 `results/<job-id>` folders (job ids sort by time) and delete older ones, except a folder whose job did not end with outcome `passed` and finished less than 14 days ago, which is kept. A folder without a readable `result.json` counts as not a recent failure and is deleted when it is older than the newest 5, except one that macOS refuses to open, which is kept (see below).

`--nightly` then adds `ci-derived-data`: delete `DerivedData` of every remaining workspace whose client is `ci`. `--weekly` adds `packages-wipe`: delete the contents (not the folder) of `packages/xcode` and `packages/swiftpm`; the action is a `skip` while the `build` lock or a package slot is held, and all three are held during the deletion. Then, on every schedule:

4. `low-disk-derived-data`: while the estimated free space is below 150 GB (150 * 10^9 bytes), delete the `DerivedData` folder of the remaining workspaces, least recently used first, until the estimate reaches 150 GB. The estimate counts what the earlier rules free. A workspace whose `DerivedData` was already wiped is not counted twice.
5. `old-records`: delete job folders under `jobs/` and session folders under `sessions/` that ended more than 14 days ago. A job has ended when its state is terminal and its `runner.lock` is not held; a session when its state is `ended` and its `session.lock` is not held. The age is the `updated_at` of its state. A record that is not ended, or whose state cannot be read, is never deleted.

Then, on every schedule, the rules for test stages (see The test stage), which delete in the stage root on the internal disk. Their paths are the workspace id (rule 8: `sessions/<session-id>`), and their JSON actions carry `"root": "stage"`:

6. `stage-of-removed-workspace`: delete the stage of a workspace that an earlier rule of this plan deletes, or whose folder under `workspaces/` no longer exists.
7. `stale-stage`: delete a stage unused for more than 7 days (the same limit as `stale-workspace`). Its last use is the modification time of its `.last-used` file; a stage without that file counts as never used.

8. `session-stage-of-ended-session`: delete a folder under `sessions/` of the stage root (see The session's internal folder), path `sessions/<session-id>`, whose session is ended or has no readable state, as a crash leftover. A session whose keeper holds `session.lock`, or whose state is readable and not `ended`, keeps its folder. It takes no lock.

A workspace stage is planned by at most one of rules 6 and 7. Stage and session folder bytes are on another disk, so they do not count toward the estimate of free space. A stage is deleted under its workspace's `.job.lock`, taken without waiting; if a job holds it, the action is a `skip` (reason `a job holds the workspace lock`).

Any deletion inside a workspace (the workspace itself, its `DerivedData` or a `results` folder) takes that workspace's `.job.lock` without waiting and holds it for the whole deletion; if a job holds it, the action is a `skip` (reason `a job holds the workspace lock`). A workspace that a live session uses (a session that is not ended whose keeper runs or is still starting, with its app inside that workspace) is also skipped. Records are deleted without a lock because the rule only touches ended ones.

`client: ci` marks a workspace as one the CI owns: `workspace-init --client ci`, usually passed by CI. `--gone-workspace` never deletes a `ci` workspace (it skips it); the stale, results, low-disk and nightly rules still apply to it. `<root>/ci/` is never touched by gc at all, at any depth, and is never emptied.

#### Output

```json
{
  "dry_run": false,
  "schedule": "nightly",
  "free_bytes_before": 600000000000,
  "free_bytes_after": 640000000000,
  "actions": [
    { "rule": "stale-workspace", "path": "workspaces/1a2b3c4d5e6f7a8b", "bytes": 12000000000, "action": "delete", "reason": "unused for 9 days" },
    { "rule": "old-results", "path": "workspaces/0123456789abcdef/results/20260101-101010-abcdef", "bytes": 4096, "action": "skip", "reason": "a job holds the workspace lock" }
  ],
  "reports": [
    { "name": "diagnostic-reports", "path": "/Users/builder/Library/Logs/DiagnosticReports", "bytes": 1048576, "count": 3 }
  ]
}
```

- `rule` is one of `gone-workspace`, `stale-workspace`, `old-results`, `ci-derived-data`, `packages-wipe`, `low-disk-derived-data`, `old-records`, `stage-of-removed-workspace`, `stale-stage`, `session-stage-of-ended-session`.
- `path` is relative to the mac-test root, or, for an action with `"root": "stage"`, to the stage root. `root` is `"mac-test"` or `"stage"` on every action. For `packages-wipe` it names the package folder whose contents are deleted. `bytes` is the allocated size, measured without following links.
- `action` is `delete` or `skip`. In a real run an action that could not be carried out (a lock was taken meanwhile, a deletion failed) is reported as a `skip` with the reason, and gc goes on with the next one.
- `free_bytes_before` and `free_bytes_after` are the space available on the volume of the root. In a dry run `free_bytes_after` is an estimate: `free_bytes_before` plus the bytes of the `delete` actions in the mac-test root.
- `reports` is empty except with `--weekly`. It measures (bytes and number of direct entries; a missing folder is 0) four folders of builder's home and deletes nothing in them: `diagnostic-reports` (`~/Library/Logs/DiagnosticReports`), `xctest-devices` (`~/Library/Developer/XCTestDevices`), `xcode-derived-data` (`~/Library/Developer/Xcode/DerivedData`) and `coresimulator-caches` (`~/Library/Developer/CoreSimulator/Caches`). `path` is absolute here.

Exit 75 when another `gc` holds `locks/gc.lock`: `mac-run: Another gc is running (it holds locks/gc.lock)`.

#### Dry run

`--dry-run` changes nothing under the root except `gc.log` and the lock file `locks/gc.lock`: nothing is moved or deleted, the trash is not emptied, and the locks on workspaces, `build` and the package slots are only read, without taking them. A dry run therefore reports every action as it plans it and cannot show a `skip` that would only happen because a lock is taken meanwhile. It appends its summary line to `gc.log` with `dry_run=true`, after one line for each [refused](#on-disk-layout) file. The trash is not counted as free space, so a dry run after `--clean` jobs can overstate the low-disk deletions.

#### The confined delete routine

All of gc's deletion, and the `DerivedData` deletion of a job submitted with `--clean`, is one routine, `ConfinedDeletion` (the files `<root>/drain` and doctor's `.doctor-probe` are removed directly by `drain --resume` and `doctor`):

- It resolves the root once with `realpath`. For the temp folders and the test file folders (see [Temporary files](#temporary-files)), which whoever writes there could replace with a link, only builder's temp folder or home is resolved, and the folders from it to the root are opened without following links. A target is a path relative to the root; absolute paths, empty paths and `.` or `..` components are refused, and so are the root, `.trash`, the folders `jobs`, `sessions`, `workspaces`, `locks` and `packages` themselves (only what is inside them may go), and `ci` and everything inside it.
- It walks from a descriptor of the root to the target's parent one component at a time with `openat(O_DIRECTORY | O_NOFOLLOW)`. A symbolic link on the way fails the walk and the target is refused, so nothing behind a link is touched.
- It does not delete in place. It renames the target into `<root>/.trash` as `<uuid>-<name>` with `renameat`, which moves a symbolic link itself and never what it points to. A rename across volumes (`EXDEV`) is refused. A target that is already gone is not an error.
- It then empties `.trash` one descriptor-relative step at a time: entries are classified with `fstatat(AT_SYMLINK_NOFOLLOW)`, directories are opened with `O_NOFOLLOW` and emptied before `unlinkat(AT_REMOVEDIR)`, everything else, links included, is unlinked without being followed. `removefile(3)` is not used.
- Every real run empties `.trash` first (leftovers of a crashed run, and folders that `--clean` jobs moved there) and again at the end. A dry run does neither.

The stage root has its own instance of the routine with the same walk, rename and emptying; only its protected names differ: `.trash` is off limits and no folder is protected, because its entries are the workspace folders themselves. The owner approved this exception outside `/Volumes/Build`: a UI test runner built on the external volume asks macOS for access to a removable volume and hangs until someone answers, so macOS UI test products run from a copy on the internal disk (see The test stage), and that copy has to be pruned there. A real run empties the stage root's `.trash` at the same times as the mac-test one.

The other places outside `/Volumes/Build` where `mac-run` deletes, also approved by the owner, are the four temp folders of its own tools and the folders of old test files, those of the hidden copies included (see [Temporary files](#temporary-files) for both). There the routine is confined to the one folder being cleaned: its trash is a `.trash` inside that folder, which stays, empty. It is never rooted at the home folder, whose `.trash` would be the user's own `~/.Trash`.

The weekly reports measure sizes with the same no-follow walk, from builder's home.

A `result.json`, `status.json` or `state.json` that stays [refused](#on-disk-layout) is not a damaged one: what it decides about is unknown, so this run keeps it. That is the job's results folder, the job's or session's record and the session's stage folder. While the keeper of a session with a refused `state.json` runs, no workspace counts as free of a live session. A workspace whose `meta.json` or `.job.lock` is refused is skipped by every rule, with that as the reason. A refused lock of a job, a session or a package cache counts as held. `gc.log` gets one line for each refused file: `<time> unknown, kept this time: macOS refused to open <path> ...`. A file that opens and does not parse counts as damaged.

#### gc.log

`<root>/gc.log` is append-only text, one line per event, starting with the ISO 8601 UTC time. In a real run each action is logged as it is decided, then the summary line:

```
2026-01-31T03:00:01Z delete rule=stale-workspace path=workspaces/1a2b3c4d5e6f7a8b bytes=12000000000 reason=unused for 9 days
2026-01-31T03:00:02Z skip rule=old-results path=workspaces/0123456789abcdef/results/20260101-101010-abcdef bytes=4096 reason=a job holds the workspace lock
2026-01-31T03:00:02Z delete rule=stale-stage path=stage/0123456789abcdef bytes=700000 reason=unused for 9 days
2026-01-31T03:00:03Z gc finished schedule=nightly dry_run=false deleted=1 skipped=1 freed_bytes=12000000000
```

Stage actions are logged with the path `stage/<workspace-id>`. A dry run writes the summary line and the lines for refused files, and no line for its actions. `freed_bytes` is the sum of the `delete` actions. `doctor`'s `last-cleanup` check looks for a `schedule=nightly dry_run=false` line.

#### Locking

`gc` takes `locks/gc.lock` (flock, never deleted) without waiting, so two runs never overlap, and holds it to the end. Jobs and sessions need no knowledge of gc: gc only takes a workspace's `.job.lock`, or the `build` and package slot locks, for the time of one deletion, never both a workspace and a global resource at once.

#### Schedule

The VM runs `reap` every 10 minutes, `gc --nightly` at 03:00 and `gc --weekly` on Sundays at 04:00 from timers, and passes `--gone-workspace` for workspaces whose source directory it no longer has. The thresholds (7 days, 5 results, 14 days, 150 GB) are fixed.

### `drain [--resume]`

Prepares the Mac for maintenance (a restart, an update). `drain` creates the file `<root>/drain` (atomically; already existing is fine); while it exists, `submit` and `session-start` exit 75 with `The Mac is draining for maintenance; run 'mac-test drain --resume' when done`. Jobs and sessions that already exist keep running. `drain --resume` removes the file (a missing file is fine). Both print the state after the change:

```json
{ "draining": true, "running_jobs": ["20260131-140309-a1b2c3"], "active_sessions": [], "safe_to_restart": false }
```

- `draining`: true after `drain`, false after `--resume`.
- `running_jobs`: ids of the jobs that are not terminal (the queue `status` lists, oldest first). `active_sessions`: ids of the sessions that are not `ended`.
- `safe_to_restart`: true when both lists are empty. Poll `drain` again until it is true.

The only thing `drain --resume` removes is the one file `<root>/drain`, with `unlink`; it is not part of gc. `doctor` warns while the file exists.

### `reap`

Housekeeping the VM runs every 10 minutes. It takes no options.

1. Sweeps dead sessions of every session (see UI sessions, Dead sessions): marks each one whose keeper died as `ended` / `keeper_died`, stops its macOS app when it is certainly the session's and deletes its folder on the internal disk.
2. Stops what is left in the session of each runner that died before its job ended (see [Compile limit](#compile-limit)).
3. [Stops](#stopping-processes) the package test processes of every workspace that no job holds, holding its workspace lock meanwhile; what it stops goes to standard error. A workspace that cannot be swept is reported there and the others are still swept. Processes of a running job are never touched. This comes before the simulators because `simctl` can hang while a leftover process fills the memory.
4. Removes stale simulator copies (see Simulator pool, Stale copies). This runs `simctl`, like an iOS checkout does; a stuck simulator service makes `reap` exit 70 after steps 1 to 3.

```json
{ "sessions_ended": ["20260131-141000-d4e5f6"], "simulator_copies_removed": ["mac-node copy sim-slot-1 job 20260131-140309-a1b2c3"] }
```

`sessions_ended` lists the sessions this call ended; `simulator_copies_removed` the names of the copies it deleted. Both are empty when there was nothing to do.

### `doctor [--interactive]`

Checks that the Mac is set up as the install expects and reports every check; the client decides what to do with a failure. Output, exit 0 whatever the results:

```json
{
  "checks": [
    { "name": "mac-ip", "status": "pass", "detail": "The Mac is at 192.168.1.210", "fix": "" },
    { "name": "wifi", "status": "warn", "detail": "...", "fix": "..." }
  ]
}
```

`status` is `pass`, `warn`, `fail` or `skip` (a check that does not apply: only `ssd-temperature` when `smartctl` is not installed). `fix` says what to do and is the empty string for a pass. The checks, in this order: `mac-ip`, `build-volume`, `folders`, `console-user`, `screen-awake`, `display`, `automation-mode`, `wifi`, `xcode`, `ios-runtime`, `simulators`, `installed-tools`, `xcdriver`, `macui-permissions`, `xcode-disk-access`, `authorized-key`, `ssd-temperature`, `macos-proofs`, `memory-pressure`, `free-disk`, `internal-disk`, `desktop`, `last-cleanup`, `drain`. `internal-disk` passes with `<free> free on the internal disk; test stages use <total>` and warns when the internal disk has less than 20 GB free (the floor of the test stage), with a fix that names what to free and `mac-test gc`. `desktop` warns when regular apps other than Finder are visible on builder's desktop (macOS UI runs and sessions hide them; see [Desktop preparation](#desktop-preparation)) and, separately, when a `UserNotificationCenter` window is on screen (someone at the Mac must answer it); otherwise it passes.

`xcdriver` passes when `xcdriver/`, `xcdriver/MacNodeXCDriver.xctestrun` and `xcdriver/Release/MacNodeXCDriverUITests-Runner.app` exist under `/usr/local/libexec/mac-node`, are owned by root and are not writable by group or others (the ownership rule of `installed-tools`). Otherwise it fails for each path that is missing or not root-owned, with the fix `Run 'make dist' and then 'sudo install/mac.sh' from the admin clone.` The check looks at the files only; it does not run the driver.

`macos-proofs` compares the running macOS with `<root>/live/last-passed-macos` and reads the menu proof of the installed harness. It warns when the macOS differs or the menu proof failed, and only reads. See [Private macOS parts](private-macos-parts.md).

`authorized-key` finds the file sshd reads for builder's keys without `sshd -T` (which builder cannot run): it reads `AuthorizedKeysFile` and `AuthorizedKeysCommand` from `/etc/ssh/sshd_config`, following `Include` in place (a relative pattern is taken from `/etc/ssh`), with the first value of a keyword winning as in sshd, and applies `Match User <list>` blocks for the user running the doctor (any other `Match` cannot be evaluated); it splits lines on whitespace and drops `#` comments; a `Match` block ends at the next `Match` or the end of its file. A file that holds the forced line (`command="/usr/local/bin/mac-node-dispatch"`, `from="192.168.1.172"`, `restrict`) passes. When the setting is one absolute path outside builder's home (such as `/etc/ssh/authorized_keys/%u`) and that file is owned by root and not writable by group or others, the detail names the file and says only root can edit it, and the warning that builder can edit the file is not added. Otherwise the ownership rule of `installed-tools` reports the file (not root-owned, writable by group or others, or missing) as a fail, and the warning stays. When the words are all below builder's home (the default `.ssh/authorized_keys .ssh/authorized_keys2`), it reads `~/.ssh/authorized_keys` and keeps the warning `Warning: builder can edit this file, so builder can remove the forced command.` Anything else is a warn that says `cannot tell which file sshd reads for builder's keys: <what blocked it>`: a config file or included file that cannot be read, a `Match` other than `Match User <list>` whose block sets `AuthorizedKeysFile` or `AuthorizedKeysCommand`, a line of `Match`, `Include`, `AuthorizedKeysFile` or `AuthorizedKeysCommand` that uses quotes or `=`, an `AuthorizedKeysCommand` other than `none`, an `AuthorizedKeysFile` of `none`, a word with a character outside `A-Za-z0-9._/%-` (so `~` is refused, as by `install/mac.sh`) or a token other than `%h`, `%u` or `%%`, or a mix of paths. It never guesses.

`macui-permissions` runs four probes and reports each problem it finds. (1) The permissions and the disclaim, as `macui permissions` prints them. A missing Accessibility or Screen Recording is a warn, never a fail, because only sessions started with driver `macui` need the grants (the default XCTest driver needs none); the detail of the first problem ends with `; these grants are needed only for sessions started with driver macui, and the default XCTest driver needs none`. The fix is the owner step: after every install, in System Settings › Privacy & Security under Accessibility and under Screen Recording, remove the old `macui` entry first (a stale entry for the same path silently does nothing), then add the path of the `macui` checked again; at its first screen capture answer Allow once on the alert; check with `mac-test doctor` (or `--interactive` at the Mac's console). When the system TCC database (read by probe 3) has a row for that path with `auth_value` 2 for `kTCCServiceAccessibility` or `kTCCServiceScreenCapture` and `macui permissions` still reports the permission as false, the detail is `System Settings lists macui for <Accessibility or Screen Recording>, but the entry belongs to an earlier build: remove it, then add <path> again.` If the database cannot be read, the plain `macui has no <permission> permission` detail is used. (2) How the installed `macui` is signed, from `codesign -dvv`: a `Signature=adhoc` binary warns (`macui is signed ad hoc, so macOS ties its grants to this exact build`) with a fix saying to approve again after every install (the owner step above) or to install a Developer ID signed `macui` (`make dist SIGN_IDENTITY=...`); an `Authority=` line (the first one, the signing certificate) is accepted, and the pass detail then reads `signed by <authority>, team <TeamIdentifier>`. (3) File-access requests: it reads the system TCC database `/Library/Application Support/com.apple.TCC/TCC.db` with `/usr/bin/sqlite3 -readonly` and warns once for each row of `macui` (matched by the real path of the `macui` beside `mac-run`; the same query also returns the Accessibility and Screen Recording rows of probe 1) for `kTCCServiceSystemPolicyAllFiles` or `kTCCServiceSystemPolicyRemovableVolumes`: `macui asked for file access (<service>, <time>): something handed it a path on /Volumes/Build. mac-node keeps macui's files on the internal disk; if a dialog for macui is on screen, either answer is fine.` The query is fixed and the path is compared in Swift, so it is never put into SQL. When the database cannot be read (the reader needs Full Disk Access, which remote users have over SSH), this probe warns `could not check: ...`; it never fails the check. The warning does not go away by itself: it stays while the row is in the database. (4) The screen-capture approval (see [macui](macui.md#permissions-and-the-responsibility-disclaim)): it reads `~/Library/Group Containers/group.com.apple.replayd/ScreenCaptureApprovals.plist` of the user running the doctor, which has one entry per executable path, and looks up the real path of the `macui` beside `mac-run`. With no entry (or no file) it warns `macOS will ask once to let macui capture the screen without the picker; at its first capture someone at the Mac must answer Allow`. When the entry's `kScreenCapturePrivacyHintDate` is in the past it warns `macOS will show macui's screen-capture alert again at its next capture; answer Allow at the Mac`. Otherwise the pass detail ends with `; next screen-capture reminder <date>` (UTC date). A file that exists but cannot be read or parsed is reported as unreadable, like any other probe.

`xcode-disk-access` reads the same system TCC database with the same fixed query and warns when it has no row with `auth_value` 2 for `kTCCServiceSystemPolicyAllFiles` whose client is the bundle ID `com.apple.dt.Xcode` or the path of the selected Xcode app (the `.app` folder in the path `xcode-select -p` prints). macOS package and unit tests run Apple's `xctest` agent, and macOS charges its access to `/Volumes/Build` to Xcode, so without Full Disk Access for Xcode a removable-volume prompt appears and the run hangs. It is a warning, never a failure: the per-user Removable Volumes grant lives in builder's own TCC database, which builder cannot read, so a missing row does not prove a prompt will appear. Fix: `System Settings › Privacy & Security › Full Disk Access: add /Applications/Xcode.app and switch it on; without it macOS package and unit tests can stop at a removable-volume prompt`. When the database cannot be read the check reports that like any other probe.

Doctor only reads the system: it never runs `simctl` and never talks to CoreSimulator (the runtimes and the device set are found on disk), and changes nothing except a short-lived probe file `.doctor-probe` in the root, created and removed to see that the volume is writable. `--interactive` additionally asks `macui` to prompt for its Accessibility and Screen Recording permissions; run it only at the Mac's console.

### `run-job <id>` (internal)

Started by submit only; refused by dispatch. Runs the job and exits with its exit code.

### `run-session <id>` (internal)

Started by `session-start` only; refused by dispatch. It is the session keeper (see UI sessions). Exits 0 when the session ended and the end was recorded, 70 otherwise.

## Job states and outcomes

| State | Terminal | When |
| --- | --- | --- |
| `queued` | no | Created by submit; the runner has not started |
| `waiting_for_lock` | no | The runner waits for the workspace lock or a global resource |
| `building` | no | `xcodebuild build` / `build-for-testing` or `swift build --build-tests` is in progress |
| `testing` | no | The test phase (after `build-for-testing`, or `swift test --skip-build`) is running |
| `finished` | yes | The runner completed; outcome says how |
| `failed` | yes | `mac-run` or the runner failed: outcome `error`, e.g. the runner could not be started or died |
| `cancelled` | yes | Cancelled; outcome `cancelled` |

| Outcome | Exit code | When |
| --- | --- | --- |
| `passed` | 0 | Build or tests succeeded |
| `tests_failed` | 1 | Tests ran and at least one failed, or package tests passed their time limit |
| `build_failed` | 2 | The build failed, or passed the [compile limit](#compile-limit) |
| `lock_timeout` | 3 | A lock was not acquired within `lock_wait_seconds` |
| `cancelled` | 5 | Cancelled |
| `error` | 70 | Anything else went wrong |

`exit_code` in JSON is the number in this table. `--follow` exits with it too.

## UI sessions

A UI session lets a client drive the app that a job built: the app runs on the Mac's desktop (`--target mac`), as a hidden copy off the desktop (`--target live`, see [Live sessions](#live-sessions)) or on a private simulator copy (`--target ios`), and each `mac-run ui` call acts on it and returns a screenshot.

### Lifecycle

| State | When |
| --- | --- |
| `starting` | Created by `session-start`; the keeper is checking its tools, then, once it holds the resource, launching the app |
| `waiting` | The resource is held by someone else, or others are ahead in the line: the session waits in the line (see Locks). `message` names its place; `waiting_for` lists the locks |
| `active` | The app runs; `ui` actions are accepted |
| `ending` | The keeper is tearing the session down (stopping the app, deleting the session's folder on the internal disk, giving back the simulator copy) |
| `ended` | Terminal. `end_reason` says why |

| End reason | When |
| --- | --- |
| `ended_by_client` | `session-end` was called, or the keeper received SIGTERM |
| `idle` | No activity for 120 s (live: 15 minutes) |
| `time_limit` | 20 minutes since the session became `active` (live: 2 hours) |
| `app_exited` | Live only: the hidden copy of the app ended by itself, other than by a crash |
| `start_failed` | The session could not start: nobody polled it for 120 s while it waited (`Nobody polled for 120 s while waiting for <lock label>`), it still waited 3600 s after its request (`Gave up after 3600 s waiting for <lock label>` and the holder), `macui` (with its grants) or the pinned AXe or the XCTest driver is missing or wrong, the XCTest driver did not answer, the app could not be copied (macOS), the simulator or the app failed to launch. `message` has the reason |
| `keeper_died` | The keeper exited without recording the end (a crash, SIGKILL, a reboot) |

A session that ended is never reused; start a new one.

On macOS, every launch of the app in a session prepares the desktop first and waits for the app's window; see [Desktop preparation](#desktop-preparation).

### Live sessions

A live session (`--target live`) drives a hidden copy of the macOS Debug app of Carrel Writer (`com.carrelwriter`, or one of its trial builds). The copy does not use the desktop, so up to eight live sessions run at once, also beside desktop work. Its app is called a live app in what agents read. Use `mac` (the desktop) for what it cannot do.

- **Light iPhone copy.** With the job of a `mac-catalyst` build, the copy runs the app's iOS code (`#if os(iOS)`) as a Mac Catalyst app. It is not an iPhone: it has the iPad idiom, mouse input, and no phone keyboard or notch. An agent looks at iOS screens in it quickly and checks the result on the iOS simulator (`--target ios`), which stays the final check. It takes the same slots and is proven the same way as a native copy, with the harness `libInject-catalyst.dylib`, whose proof records are its own. Which harness a copy gets follows from the app: one with `UIDeviceFamily` in its `Info.plist` has iOS code.
  - **Start one.** `submit --action build --platform mac-catalyst`, then `session-start --target live --app-job <that job>`. A build that did not produce a Catalyst app fails.
  - **Size.** Every scene has the screen of an iPhone 17 Pro, 402x874 UIKit points with a compact width, from the start and after `app_launch` (UIKit rounds them to 403x875). The size reached is checked only at start: a start that cannot reach it fails and names the size. The iPad idiom shows these points at 77 percent, so pictures and coordinates are about 310x673 points, plus the strip.
  - **Tree and clicks.** A row far off screen is not in the tree: scroll first. A click by identifier or label first scrolls the element clear of the bars; one that stays covered is refused. UIKit's hit test does not tell apart what SwiftUI draws in one hosting view, so a SwiftUI overlay over a row, in a `ZStack` for example, gets the click and the result still says success: look at the picture after a click.
  - **Pictures** carry the strip `Light copy, not an iPhone` at the bottom. Menus are drawn by the harness, so their looks are not the app's.
  - **Refused:** `drag`, `hover`, `audit`, `window_resize`; arrow, page, home, end and forward-delete keys; Option and fn; Shift-Tab; typing and every other plain key while no text field has the focus; and, as UIKit ways out of the copy, links, printing, sharing, document and photo pickers, mail, previews and web sign-in.
  - **Use it** for layout, flows, typing and iOS-only logic. Use the simulator for touch, the keyboard, safe areas, the looks of sheets and menus, and the final check.

- **Slots.** A session holds one [hidden copy slot](#hidden-copy-slots) for its whole life, one of `live-slot-1` to `-4` or else of `shared-slot-1` to `-4`, and waits for one in line like any other resource. The copy in `live-slot-N` has the bundle id `com.carrelwriter.live-N` and the one in `shared-slot-N` `com.carrelwriter.live-(4+N)`, so each slot has its own app container. The container stays between sessions.
- **Trial builds.** An app with bundle id `com.carrelwriter.trial.<name>` (`<name>`: small letters, digits and `-`) runs as `com.carrelwriter.live-N` like the app itself, so it gets no container of its own. What a trial build does only under its own id (its kept sample book, erasing itself) is inert, and its link to the helper app is blocked. Files a trial writes to Application Support stay in the slot's container.
- **Copy.** The keeper copies the app into the session's internal folder, gives it the bundle id of the slot, sets `LSBackgroundOnly` and signs it again (ad hoc, with the app's own entitlements; an app without entitlements is `start_failed`).
- **Harness.** `libInject.dylib`, installed beside `mac-run`, is loaded into the copy (`DYLD_INSERT_LIBRARIES`). It keeps the windows invisible, blocks what would reach the desktop or shared pasteboards, draws the screenshots and carries out the actions. No app build contains it. No privacy grant, `macui` or XCTest driver is used.
- **Data.** The copy starts with `--fixture=<name>`, or with `--clean-store` without `--fixture`, so it never opens the owner's library. Every start of the session also passes `--kept-store=<session id>`. At the session's first start the harness empties the copy's own preferences (`com.carrelwriter.live-N`, never another domain), so nothing saved there by an earlier session of the slot is read.
- **Database check.** At every start, and in the block proof, the harness lists the database files the copy holds open. A start waits up to 3 s for one; the block proof looks once, 2 s after it shows its windows. No open database, or one outside the copy's own temporary folder, stops the copy, and the call that started it fails saying which.
- **Quit and start again.** `terminate` quits the app as its Quit item does, so what it saves on quitting is saved; an app that has not ended after 5 s is killed and the reply has a `note`; so ends a quit that a dialog holds, also one that is open already. The session stays active with no app: `screenshot` and most actions are then 65 `No app is running in this session ...`, while `launch`, `terminate` and `logs` work. `launch` quits the app if it runs and starts it again with `--arg` values, which are not remembered for the next `launch`. An argument must be `--name` or `--name=value`; `clean-store`, `fixture`, `kept-store`, `render-screens` and names that begin with `workshop-` or `swap-` are refused (65). The reply's `data` is `kept` when the new copy opened the same database files as the one before and `new` otherwise, then with a `note` that says why. **Data is kept only if the app build supports `--kept-store`**; with any other build every start opens an empty store or prepares the fixture anew. With a build that keeps its store, a later start passes `--clean-store` in place of `--fixture`, so the fixture is not prepared again. The app's settings are not kept: the app empties the settings of a clean or kept store as it starts. A copy that [crashes](#live-sessions) leaves the session active with no app, as `terminate` does, and `launch` starts it again; the data is then kept or new as after any `launch`. An app that ends any other way than with a clean exit or that kill, during a quit or just before it (a crash, the memory limit, a signal), has that end named in the reply's `note`. A start that fails leaves the session active with no app and is 65 with the reason; call `launch` again. The call asks the keeper through `app-request.json` in the session's folder (an id and an expiry of 10 s) and waits up to 45 s for `app-result.json` (a quit takes at most 5 s, a start 30 s and the end of a copy that did not start 5 s); it gives up with 65 as soon as the session is ending. The keeper then kills a copy that is still quitting and gives up a start. The keeper does not repeat the proofs.
- **Window size.** `window-resize` sets the size of the main window, title bar included, within the limits that hold when a user resizes it, and keeps its top left corner. A size the window does not reach within 10 points is 65 naming the size reached, and the window keeps that size. Height is limited by the Mac's screen; width is not. A window that is not resizable, in full screen or behind an open modal dialog is 65; leave full screen or answer the dialog first. A new session opens at the app's default size.
- **No window.** After `cmd` `w` closes the window, `screenshot` and the actions that draw say so and name the Window menu (for Carrel Writer `menu-select` `Window`, `Carrel Writer`); `tree` is 77 `<bundle id> has no window on screen; if it was closed, reopen it from the Window menu`.
- **Logs.** `logs` returns what the copy wrote to standard output and standard error, its `Logger` lines included, without the harness's own lines. It works also after `terminate`.
- **Keyboard navigation.** `--keyboard-navigation true` runs the copy with macOS's "Keyboard navigation" (System Settings > Keyboard) on, so that Tab and Shift-Tab also reach buttons and other controls. Only that copy is changed: the harness answers its read of the setting, and the Mac's setting is not touched. Without it the copy reads the Mac's real setting. An app reads the setting once, as it starts, so a change takes a restart: `launch --keyboard-navigation true|false` restarts with that value, and a `launch` without it keeps the session's value, also after `terminate` or a crash. The keeper holds the value, and keeps a new one only once the app started with it. Each start with it on checks that AppKit reports it as on. Once for each harness build and macOS build, the first such start also launches a proof copy that checks that Tab reaches an AppKit button and a SwiftUI button, giving the focus up to 5 s to arrive (`<root>/live/keyboard-navigation-proven-<sha256>-<macOS build>`; only a pass is recorded). At the session's first start the proof empties the copy's preferences, as the other proofs do; in a `launch` it keeps them, has 20 s, and ends when the session is ending. A start that does not pass fails (`start_failed`, or 65 for `launch`, which leaves the session with no app). When a check answered no, the message is `Keyboard navigation could not be turned on in this live app: <what failed>. The likely cause is a macOS change (this Mac runs macOS <version>) ...`. When the proof could not finish (no window, out of memory, a crash, the time limit), it is `Keyboard navigation could not be checked in this live app: <why>. Tab results are not available. ...`. A `launch` whose proof passed but left too little time to start the app says to call `launch` again. Sessions that do not ask for it run neither check.
- **Proofs at start.** Each start first launches the copy once to prove that the harness keeps this build invisible: windows of unknown classes are refused, and the app's own window is on screen but transparent. Once for each harness build and macOS build, another launch proves that the harness ends a copy that shows a window (a 40x40 red window flashes once at the bottom left of the screen); the marker is `<root>/live/watchdog-proven-<sha256 of the harness>-<macOS build>`. A failed watchdog or block proof is `start_failed`, no copy starts, and the message says when macOS differs from the one the proofs last passed on. Once for each as well, a menu proof checks that every private part the menus need is there and draws a test menu with a submenu, in each way of placing it, with none of its windows on screen; a hang ends at the proof's 60 s limit. Its result is `<root>/live/menu-proof-<sha256>-<macOS build>`: empty when it passed, else a fixed kind of failure and the names of the parts (never the log's own words). Only an empty record draws AppKit's menus. A failed menu proof stops nothing: copies draw stand-ins. A proof that could not run (no window, out of memory, ended before it presented) is not recorded and is tried again at the next start, and a failure never replaces a pass. Until the menu proof has passed, the watchdog and block proofs run without the menu hooks; after a pass the block proof runs again with them. `<root>/live/last-passed-macos` holds the macOS that all proofs last passed on, written once a copy has started or a `hidden-ui` job has its verdict, so a change is not forgotten by a start that fails. The session's `note` (in the JSON of `session`) says once that macOS changed and the checks passed, and at every start that menus are stand-ins and why; a `hidden-ui` job puts the same text in its `warnings`. Two copies that start at once may both prove; each file is written whole.
- **Pipe.** A `ui` call writes one JSON line to a FIFO that is the copy's standard input and reads the reply from the file that is its standard output. A copy that does not answer in 20 s, or has exited, is 70.
- **Memory.** A copy that holds more than 1 GB ends with exit 92. The call that was on its way, and the session's end message, say that its memory ran out, how much it held and what holds less; a `hidden-ui` test fails with the same words.
- **Clicks.** A click moves the copy's own pointer and clicks what is at that point. It first makes the window at that point key, as the real app does. Windows are ordered, for clicks and for the picture alike, by the level of a window with its sheets and popovers, then the one that holds the key window, then a sheet or popover above its parent. A click on a disabled button, menu button, pop-up button, checkbox or radio button is 65 `"<name>" is disabled`. `tap` by id or label on an element that another window covers is 65, and nothing is clicked. A click on a window itself first makes it key, so it comes to the front, as under XCUITest.
- **Segments without a frame.** Some segmented controls show the accessibility tree stand-ins whose frames are false (SwiftUI `accessibilityRepresentation`, for example Carrel's view tabs): their segments are bunched and do not fill the group. `tree` gives each such segment **its group's frame**, not its own. `tap` by id or label clicks that segment's equal share of the group with the pointer and, when that does not select it, the centre of its own frame, so the app's own gesture runs. When neither selects it the call is 65. `tap` by x and y clicks that point.
- **Keys.** With `option`, a key gives what the Mac's keyboard layout gives for it, and a dead key (`option` `e`) composes with the next `key`. `type` does not compose with it: the app finishes the pending accent and takes the text as given. `key` refuses `cmd` with `control` and `d` or `space` (77): they open a window of another process. It refuses `cmd` with `shift` and `slash` (77), which opens the Help menu.
- **Scroll.** `scroll` sends a wheel event, inside the copy, to the view under the point (without `--x`/`--y`, the middle of the key window), so the app's own `scrollWheel` runs. One `amount` is 50 points, and the content has moved when the picture is taken. When no scroll view under the point has moved within 0.5 s, the call is 65 `No scroll view at that point scrolled <direction>: ...`; the event was sent, so a view that uses the wheel for something else has received it. Scrolling works over a disabled control, as with a real wheel.
- **Drag.** `drag` presses at the source, moves to the target in 12 steps, rests `--hold-seconds` and releases, with the modifier keys held. No drag session of the system starts. When the app asks for one through `NSView.beginDraggingSession` (SwiftUI `.onDrag`, list and table reordering), the harness delivers the drag to the view under the target that accepts it, with a pasteboard of the copy's own; when none accepts it, the call is 65 and nothing is dropped. A drag that the app starts in any other way is 65. The source is checked like a click (covered or disabled is 65); both ends must be in view at once: when scrolling one end into view moves the other, or moves anything while one end is a point, the call is 65 and nothing is dragged. An end that is a point is not scrolled into view: one outside the app's windows, where a real pointer would press or let go on the desktop, is 65 with the point, and nothing is dragged. A drag that AppKit takes as a window drag (from the title bar or a draggable background), or that the app starts with `performDrag(with:)`, moves the copy's window by the pointer's way, off the desktop; the title bar does not pass above the screen's visible part. Where AppKit resizes a resizable window (its edges and corners, also from up to 4 points inside them), a drag resizes the copy's window; the size can end a little short of the pointer's way, and a resize past the window's minimum size succeeds and changes nothing. As in AppKit, `option`, `cmd` and `control` narrow the drop to a copy, a generic operation or a link. The XCTest driver's checks of the straight path and screen edges do not apply.
- **End.** The keeper closes the pipe, which ends the copy (killed after 5 s), then does the usual teardown. When the copy ends by itself, the session ends with `app_exited`, unless it crashed (see Crashes). If the keeper dies, the copy ends when its pipe closes; a copy whose main thread hangs during a command does not see that, and the harness's parent watcher ends it. The harness ends a copy after 2 hours and 5 minutes at the latest.
- **Light and dark.** `appearance` sets the look that the copy sees as the system's, in that copy only: the Mac and other copies are not changed. It stays for later starts of the app until the session ends, also when the call that asked for it failed; a new session starts light. A look that the app sets itself still wins. No public API does this for one process, so the harness calls AppKit's private `+[NSAppearance _setSystemAppearanceTestingOverride:]`. If a macOS update drops it, `appearance` fails with 65 and the rest of the session works.
- **Menus.** A right-click and a click on a pop-up or pull-down button open a menu that is never put on screen. The harness keeps it, draws it in the picture, in the appearance of the window it belongs to, and lists it in `tree` and `menu-list`. `tap --label` on an item chooses it; `key --key escape` or a click elsewhere closes it. While it is open it gets the keys, as an AppKit menu does (an alternate item, which AppKit shows in place of the one above it while its modifier keys are held, is left out of the picture and of `menu-list` of the open menu, and the arrows skip it; choosing it by its exact label still works): it opens with nothing highlighted, a pop-up button's menu at its selected item; `up` and `down` move over the enabled items and stop at the ends, `right` enters the highlighted item's submenu and `left` leaves it; `return` and `space` choose the highlighted item or enter its submenu; a `cmd` shortcut goes to the app, and other keys and `type` are 65. A submenu of an open menu shows in `tree`, and its item can be chosen by label at once. `hover` on an item that has a submenu opens it, a `click` or `tap` on such an item does the same, and hovering another item of the menu, or anything outside the menu, closes it; the menu stays open. For each picture AppKit presents the menu once, with its tracking made inert and its windows never ordered in, Core Animation's renderer draws them, and the menu is cancelled (see [Private macOS parts](private-macos-parts.md)). A context menu lies at the pointer, and a pull-down or pop-up button's menu where AppKit puts it; a menu that would leave the picture is moved into it. When the menu proof failed or a presentation fails, the harness draws a stand-in that says so in its first row, in which a submenu lies beside its parent, or, where the picture ends there, below the parent's highlighted row. Section headers are not highlighted. `menu-list` with a path lists a submenu of the open menu, and `menu-select` chooses in the open menu when the path's first title is one of its items, else in the menu bar. A disabled or hidden item opens no submenu and nothing in it is chosen, and the submenu of a [refused item](#live-sessions) does not open, by click, hover or key. As in AppKit, a delegate hears that its menu closed before the chosen item's action runs, and the action runs also when the delegate then takes the item out. A menu's delegate is asked to fill it (`menuNeedsUpdate(_:)`, or `numberOfItems(in:)` with `menu(_:update:at:shouldCancel:)`) and told when an open menu and its submenus open and close. A right-click that opens no menu succeeds, as on the desktop: an open menu is in the picture and, as `AXMenu`, in `tree`. A SwiftUI list row that the list cannot select (`.selectionDisabled()`) keeps a copy's right mouse down to itself, so the harness then hands it to the list, whose own code opens the row's menu.
- **Menu items of other processes.** Look Up, Translate, Search With Google, Share, Services, Writing Tools, Speech, AutoFill, dictation, the character viewer and Help are refused (77 `"<title>" is not available in a live app`) wherever the item is, and `menu-list` shows them with `available: false`. They are told by the item's action and by the system's Services menu, never by a title. `key` refuses the chord of a Services item the same way.
- **Dialogs.** Alerts run: an `NSAlert`, a SwiftUI alert or confirmation dialog shows in `tree` and the picture as a sheet or dialog, hidden like every window, and its buttons answer it. While a modal dialog is open, a click, a drag or a menu item outside it is 65, and so is a shortcut of a menu item other than Cut, Copy, Paste, Delete, Select All, Undo and Redo; other keys go to the dialog. A call whose click, key, menu item or drop opens a dialog answers as soon as the dialog is open. A click, hover, scroll or drag whose pointer was still on its way when a modal dialog opened is 65 `A dialog ("<message>") opened while the pointer moved; nothing was clicked or moved`: answer the dialog and send it again. After that answer the next click on an AppKit button may be lost. A menu item whose action waits without a dialog of its own, as Quit does for a sheet, answers too. The Help button of an alert does nothing.
- **Open and save panels.** Another process draws the real ones, so a stand-in window of the copy answers `runModal`, `beginSheetModal(for:)` and `begin`, which SwiftUI's `fileImporter` and `fileExporter` use too. It is presented as the app presents the panel (a sheet is modal to its window only, and AppKit runs the completion handler), has the identifier `open-panel` or `save-panel` with `OKButton`, `CancelButton`, the panel's message and accessory view, and asks the delegate's `shouldEnable` and `validate` (open and save) and `userEnteredFilename` (save). The app's own `ok(_:)` and `cancel(_:)` answer it. An app without the entitlement `com.apple.security.files.user-selected.read-write` (or `read-only`, for an open panel) gets none, because it could not do the same on a desktop.
  - **Save.** The name field `saveAsNameTextField`, the allowed types and the folder. `OKButton` gives the app a URL in a new folder `harness-saved/<uuid>` in the temporary folder of the copy's own container, and the app writes the file itself. Only the last part of the typed name counts, also of the one the delegate gives; the folder cannot be changed.
  - **Open.** The list of one folder (names, click to select, ⌘-click or ⇧-click for several where the app allows it, double-click to open a folder) with the types and choices the app asked for. ⇧⌘G or a typed `/` opens the field `PathTextField`; while it is open nothing can be chosen and `OKButton` is disabled: Return goes to the path (a folder is shown, a file is selected), and a second Return or `OKButton` chooses. It starts in the folder the app names, or else in that of the file chosen last, so a file the app just saved is listed there.
  - **Which files.** Only files that resolve, symbolic links followed, inside the copy's own container or the app bundle: never the user's own files, also not through the container's links to the Desktop and Downloads. Another path is shown as refused (`harnessOpenRefusal`), and `OKButton` stays disabled until another path or a row is chosen; the folder the app bundle lies in is outside too. A `hidden-ui` test's own files are the exception: when it types the absolute path of a file or folder that it made in the temporary folder, the test layer first sends the bytes (up to 20 MB), and the folders, empty ones too, to the copy, which keeps them in its container and finds them under the typed path. The temporary folder is builder's shared one, so what was there before the test began, and what lies in an `mn-` folder of mac-node, is never sent. A live session has no such way in: it opens files that the app itself wrote, or ones in the app bundle, so a picture of your own can be put into a document only in a `hidden-ui` test.
  - **Not imitated.** The sidebar, search, column and icon views, type-to-select, arrow-key navigation between folders, "New Folder", the save panel's own folder choice and its "replace?" question, and a drop onto the panel.
  - The saved and sent files stay in the container's `tmp` folder and age out under the 24-hour rule of [Old test files](#temporary-files), for a live session and a UI test copy alike.
- **Spelling panel.** It opens and corrects the copy's text. AppKit gives it the system look, not the app's: light in a copy whatever the Mac's is, until `appearance` sets it. A language chosen in its language menu changes the copy's spelling language alone: the real menu also saves it for every app, which a copy does not. `Automatic by Language` and `Open Text Settings…` there change or open things outside the copy and are refused (77). Learn writes the user's dictionary and Define opens Dictionary, so a click on them is 77: a learned word lives in the system's spell server, which the copy cannot stand in for, and Define changes nothing in the app. A text view's `Learn Spelling` and `Unlearn Spelling` run and change no dictionary. `Ignore` in the panel and `Ignore Spelling` in a text view's menu put the word on that document's ignored list in the copy, where the app reads it; the spell server is not told. The panel's language menu opens as every pop-up button's does.
- **Blocked dialogs.** A live app cannot show another modal window, or an open or save panel that has no stand-in (see above): the harness blocks it, and the call that made the app ask is 65 `The app asked something in a dialog that a live app cannot show: "<title>"` followed by `. The app may show no further dialog: start a new session` (without the title when it is unknown). What the app would have done after an answer does not happen, and after a blocked panel sheet the app may treat it as still open: later actions that would ask do nothing and report success.
- **Cursor.** Every picture shows the cursor in the shape the app asks for ([The cursor in pictures](#the-cursor-in-pictures)).
- **Right-click, double-click and hover.** They follow the rules of Clicks: a covered element is 65, a disabled button is 65. A segment without a frame of its own takes a single left click only (65 otherwise). Hover effects of SwiftUI views and of tracking areas show; tooltips never do.
- **Full screen and tiling.** No Space is made and the desktop does not change. `Enter Full Screen` (View menu) gives the copy's window the screen's frame and the full-screen style, sends the transition's notifications, hides the window buttons and, unless a toolbar stays on screen, gives the title bar's strip to the content; `Exit Full Screen` restores it, and so does closing the window. A window in full screen is not moved or resized by a drag. The menu bar, the Dock, `NSApp.presentationOptions` and the screen's visible frame do not change. In the Window menu, `Move & Resize` offers the halves; other tiling items are left out.
- **Not available.** Minimize, Hide Others and Show All would change the shared desktop: choosing one by `menu` or a click on its menu item is 77, and by key or window button it does nothing and the harness logs it. The green button does nothing in the same way.
- **Other apps.** A copy opens no file, link or app, shows nothing in Finder and sends no notification: the calls answer "no" or an error, and the harness logs them.
- **Crashes.** A copy that crashes ends with exit 91, so that macOS shows no crash dialog on the desktop. The app's own message is in the session's log. Before it ends, the harness writes into its log the signal, its code, the fault address, whether the main thread crashed, and the backtrace of the crashed thread (`GUARD CRASH` lines: the addresses first, then each one as image and symbol offsets). A live session stays active with no app after exit 91, or after a crash signal that the harness did not catch; its limits still apply. Any other end, a SIGKILL or SIGTERM among them, ends the session. A stack overflow on another thread than the main one, and a kill by the kernel, are not covered: macOS can still report them.
- **Signing.** The app must be sandboxed and have no app groups, temporary exceptions (other than the two that Xcode adds to a build for testing, with its values), keychain access groups, iCloud or ubiquity entitlements, or the start fails: a copy must not be able to open the owner's library.
- **Development builds.** A debug build of `mac-run` starts live sessions only with `MACNODE_DEV_ROOT` set to a folder under `~/mac-node-dev`, which then holds its whole root and stage. With it set, `submit` and `run-job` take only `--kind hidden-ui` jobs, and `mac-run` refuses (77) other jobs, `reap`, `sims-setup`, `gc` and a session start for another target, because simulators and caches are still production's. A development root's jobs claim none of builder's temp folders. It has its own locks, so it can build and run copies beside production, and neither side counts the other's copy slots. The app containers are not separate: the copy in slot `N` has the same bundle id on both sides, so a development copy and a production copy of the same slot can run at once and share one container. Release builds ignore the variable.
- **Rollback.** An older `mac-run` cannot read a live session's record, and one such record stops every job. Remove the folders of the sessions whose `request.json` has `"target":"live"` before you install an older `mac-run`.

#### The cursor in pictures

A picture of a hidden copy, in a live session and in a `hidden-ui` test (`screenshot()` and the kept picture of a failed test), shows the mouse cursor where the copy's own pointer is. The Mac's real cursor is neither read nor changed. The pictures that the [accessibility audit](#hidden-ui-tests) judges have no cursor.

**How it is chosen.** The harness keeps what the app asks macOS for, and does not pass it on: `NSCursor`'s `set`, `push`, `pop`, `hide`, `unhide`, `hideUntilChanged` and `setHiddenUntilMouseMoves`, on any thread, and what the window under the pointer answers for its cursor rects. So it follows the app at run time, with no list of controls and nothing specific to one app: AppKit, SwiftUI `pointerStyle` and `onHover`, web views and custom cursors, which are drawn from their own image at their own hot spot.

- **How long a request holds.** What the app asked for stays until the pointer leaves a tracking area or the window it was asked over, or the window's answer changes. So a parent's cursor stays while the pointer is over a child that asks for none.
- **Hover.** SwiftUI calls no hover handler for a pointer coming into a view while `+[NSCursor _isHidden]` is true, and macOS answers that for the whole Mac, so typing anywhere on it silenced hover in every copy. The harness makes the method answer for the copy's own cursor: true only while the app itself hides it. The window server also tells a window that opens under the Mac's real pointer that the pointer came in, hidden or not; SwiftUI then heard no hover from the copy's own pointer there. From its start the harness answers AppKit with the copy's own pointer position, and lets no enter or exit event that AppKit received reach the copy's views. Until the first move `NSEvent.mouseLocation` therefore lies on no screen, so an app that force-unwraps the screen under the pointer at launch crashes in a copy.
- **A resting pointer.** Before each picture of a live session or a `hidden-ui` test, what is under the pointer is looked at again, as after a scroll, a new window size or a closed window. The copy's pointer moves a point aside and back, without which SwiftUI does not look again. So the app gets extra mouse moves each time a picture is taken: an `onContinuousHover` or `mouseMoved` handler is called, and what draws as the pointer moves can draw, such as controls that hide until the mouse moves. A view or window whose edge lies within that point can also hear the pointer leave and come back.
- **Other rules.** While a menu is open the cursor is the arrow. A request that comes from a window covered by another at the pointer, a text view under a popover for example, is not taken. A drag ends with one more pointer move at the release point, and every move ends with one extra step there.
- **Subclasses of `NSCursor`** are left as they are: what they ask for reaches `NSCursor`'s own methods. One that overrides `set`, `push` or `pop` and never calls `NSCursor`'s asks AppKit for nothing, so the picture keeps the cursor before it.

**`screenshot.cursor`** (live sessions only) is one of:

- the name of a standard `NSCursor`: `arrow`, `iBeam`, `iBeamVertical`, `pointingHand`, `openHand`, `closedHand`, `crosshair`, `columnResize`, `rowResize`, `resizeLeft`, `resizeRight`, `resizeLeftRight`, `resizeUp`, `resizeDown`, `resizeUpDown`, `disappearingItem`, `operationNotAllowed`, `dragLink`, `dragCopy`, `contextualMenu`, `zoomIn` or `zoomOut`. Where macOS gives one object for two names, the first of the two in this list is given;
- `custom`: any other cursor;
- `hidden`: the app hides the cursor, as while text is typed; the picture then has none;
- no field: the pointer has not moved yet or is outside every window of the app, the cursor's image is larger than 512 points a side, or the harness cannot tell (below). The picture then has no cursor.

**Limits.**

- It takes private AppKit methods (among them `-[NSWindow _setCursorForMouseLocation:]` and `_NSTrackingAreaAKManager`). Where a macOS lacks one, or has it with other types, pictures show no cursor, there is no `cursor` field and the copy's log says `cursor off` with what is missing; the app's requests are still not passed on to macOS. A macOS update can also change what the methods do while they still exist, which shows as a wrong shape. `swift test` on the Mac (`InjectTests`, `Tests/InjectTests/CursorTests.swift`) is the check to run after an update.
- SwiftUI's `Link`, and a link in SwiftUI `Text`, show the arrow in a hidden copy.
- What another process would draw, such as the cursor of a system drag and drop, is not shown.

### Hidden copy slots

Live sessions and `hidden-ui` tests run hidden copies of the app and share one pool of 12 slots, so at most 12 copies run at once:

| Slots | Taken by | Bundle id of the copy in slot `N` |
| --- | --- | --- |
| `live-slot-1` to `-4` | live sessions | `com.carrelwriter.live-N` |
| `uitest-slot-1` to `-4` | UI tests | `com.carrelwriter.uitest-N` |
| `shared-slot-1` to `-4` | either | `com.carrelwriter.live-(4+N)` or `com.carrelwriter.uitest-(4+N)` |

So at most 8 live sessions and at most 8 test copies, and a live and a test copy never share an app container. Both take their own slots first. Live sessions go first for the shared slots: while a live session waits for a slot, no test takes a shared one. A running test is never stopped for it, so the session gets the first shared slot that a test leaves. A development root has its own locks, so it and production each have a pool of 12.

### The XCTest driver

A macOS session started with `--driver xctest` (the default) acts on the app through a UI test that `mac-run` runs for the length of the session, so no privacy grant is needed. The driver's own contract (the request and response, the commands it serves, the checks, the tree, resize, how it stops) is [xcdriver.md](xcdriver.md); this section is what `mac-run` does around it. `mac-run` still starts, terminates and resets the app itself (`macui launch` and `macui terminate`, which need no grant).

- Where: `<internal>/driver/` in the session's internal folder (see The session's internal folder). It holds `products/` (a copy of `xcdriver/` beside `mac-run`, made with Homebrew `rsync -a --delete` like the app copy, so the runner runs from the internal disk and the stage sweep at the next session start stops a leftover one; `MacNodeXCDriver.xctestrun` is in it), `xcodebuild.log`, `result.xcresult`, `DerivedData/`, and the files of a call below.
- Start (keeper, after the app is launched): writes `products/MacNodeXCDriver.xctestrun` over the copied template, adding `MACNODE_XCDRIVER_DIR=<internal>/driver` and `MACNODE_XCDRIVER_MAX_SECONDS=<20 minutes + 120 s>` to the test target's `TestingEnvironmentVariables`. The template's `__TESTROOT__` stays: the file sits in the products folder, and `xcodebuild` resolves it to that folder. It starts `xcodebuild test-without-building -xctestrun <it> -destination platform=macOS -derivedDataPath <internal>/driver/DerivedData -test-timeouts-enabled NO -resultBundlePath <internal>/driver/result.xcresult` as a child of the keeper, with `DIRHELPER_USER_DIR_SUFFIX=mn-d` and `TEST_RUNNER_DIRHELPER_USER_DIR_SUFFIX=mn-d` in its environment (see [Temporary files](#temporary-files)), with its output in `xcodebuild.log`, then sends `hello` until the driver answers, for at most 60 s (a try waits 3 s). It gives up at once when `xcodebuild` has exited.
- A call: `mac-run ui` makes a random token (32 bytes from `SecRandomCopyBytes`, as hex), listens on `127.0.0.1` with a port the system chooses and writes `<internal>/driver/request.json` atomically (a temporary name, renamed), readable by the owner only. The request carries the argument list of a target-bound `macui` command: its name, `--pid --bundle-id --app-path` from the session's state (as for `macui`), then its options. `type` gives its text as `--text-file`, the `type.txt` of the session's internal folder, which the driver reads; `capture` gives `--output`, which the driver ignores. `mac-run` accepts one connection, requires the token line and the request's id, decodes the response and removes `request.json`, on every path. The format is in [xcdriver.md](xcdriver.md#request-and-response).
- Wait: a call waits 60 s for the connection.
- Exit codes: `mac-run` keeps the driver's 65 and 77 and reports every other code as 70 with the driver's message. A driver that sends 70, does not answer in time, answers with a wrong token or breaks the connection is also 70, with a message that says what failed. Every such failure, and a start failure (see The keeper), ends with this advice: `The XCTest driver failed; end this session and start a new one with driver "macui" (it needs macui's Accessibility and Screen Recording grants, given at the Mac).` When the driver sends no message the advice stands alone; otherwise it follows the message and a full stop.
- Capture: the driver answers `capture` with the capture area's frame in points and a PNG at the screen's pixel density; `mac-run` writes it to the `--output` path, `screen.png`, and encodes it like any screenshot (the PNG is scaled to one pixel per point, long edge at most 1280).
- Stop (keeper, at teardown, before it stops the app): creates `<internal>/driver/stop`, waits up to 10 s for `xcodebuild` to exit, then sends it SIGTERM (and waits 5 s more). The driver also ends when its folder is gone (the session's folder was deleted) and after `MACNODE_XCDRIVER_MAX_SECONDS`, so a runner whose keeper died stops by itself once the dead-session sweep has deleted the folder.

### Limits

- Idle limit: 120 s (live: 15 minutes). The last activity is the modification time of the session's `activity` file. A `ui` call counts as activity when it has taken the action lock and again when it has finished; waiting for a starting session or for the action lock does not count, and neither do `session` on an active session, `session-end` and `status`. The keeper touches it when the session becomes active. Time spent waiting in the line counts toward neither limit: the idle clock and the 20 minutes start when the keeper takes the resource.
- Absolute limit: 20 minutes (live: 2 hours) from the moment the session became `active`; `ends_at` shows it.
- While the session waits in the line, `session <id>` and `ui` calls are polls that touch `activity`. The keeper ends the session with `start_failed` when nobody polled for 120 s (counted from the last poll, or from `submitted_at` when there was none) or when 3600 s have passed since `submitted_at`.
- The keeper checks every second. When several apply, a request to end wins over `time_limit`, which wins over `idle`.

### The keeper

`mac-run run-session <id>` is started by `session-start` as its own session leader with output appended to the session's `log.txt`, like a job runner, so it runs whether or not a client is connected. It ignores SIGHUP and SIGPIPE and treats SIGTERM as a request to end. Its liveness is the flock on `session.lock` (the kernel drops it when the process dies), and it holds the resource lock beside it.

1. Takes `session.lock`.
2. macOS, driver `macui`: runs `macui permissions` (20 s timeout) and ends with `start_failed` unless macui has both Accessibility and Screen Recording, with the message `macui lacks Accessibility; `, `macui lacks Screen Recording; ` or `macui lacks Accessibility and Screen Recording; ` followed by the owner step (see `macui-permissions` in `doctor`). Without the check a session would start, because `macui launch` needs no permission, and then every screenshot and action would fail with exit 70. macOS, driver `xctest`: checks that `xcdriver/MacNodeXCDriver.xctestrun` exists beside `mac-run` (see Tools beside mac-run) and ends with `start_failed` and `The XCTest driver is not installed beside mac-run (<path>). ` followed by the advice of [The XCTest driver](#the-xctest-driver) when it does not; it needs no privacy grant. iOS: checks the pinned AXe (see Tools beside mac-run).
3. Takes the resource (see Locks).
4. Creates the session's folder on the internal disk (see The session's internal folder). macOS: copies the app into it (see The app), then launches the copy with `macui launch`. iOS: checks a simulator copy out of the pool, installs the app and launches it.
5. macOS, driver `xctest`, after the launch: starts the XCTest driver (see The XCTest driver) and waits until it answers `hello`. When it does not, the session ends with `start_failed` and the message `The XCTest driver did not start: <reason, with the end of xcodebuild.log>. ` followed by the advice of [The XCTest driver](#the-xctest-driver).
6. Becomes `active`, and every second checks the limits.
7. Teardown: takes the session's `action.lock` so no action is running (waits at most 60 s, then goes on anyway), state `ending`, macOS driver `xctest`: stops the XCTest driver (below), stops the app (macOS: first reads the app's pid from `state.json`, because `ui launch` and `ui reset` start the app again with a new pid that only they store; then `macui terminate`, then every process whose executable is inside the session's internal folder is stopped as after a test run, see Desktop preparation), deletes the session's folder on the internal disk, checks the simulator copy in to the pool (iOS; the pool removes it), releases the resource, writes `ended`, then releases `session.lock`. A client that sees `ended` can therefore start a new session at once.

Any failure while starting goes through the same teardown with `start_failed`. A failure to stop the app, to delete the internal folder or to check the copy in is logged in `log.txt` and does not fail the teardown.

If the keeper dies without writing the end, every reader (`session`, `status`, `ui`, the pool) reports the session as `ended` with `end_reason` `keeper_died` and message `Session keeper exited without finishing`, derived from `session.lock` not being held. Reading never writes that state; the dead-session sweep does (below). A freshly created `starting` session is given 30 s to get its keeper running before that applies.

### Dead sessions

`session-start` (for every session) and `session-end` (for the session it ends) sweep dead sessions: sessions not recorded as `ended` whose keeper is gone. The sweep writes `ended` / `keeper_died` and, for a macOS session whose state has an app pid, terminates that process only when all three hold: the pid is running, its enclosing app's bundle identifier equals the recorded one, and its executable is inside the recorded app path. Any mismatch leaves the process alone (the pid may have been reused) and is reported on stderr. After that step, for every dead session it ends (macOS or iOS), the sweep deletes the session's folder on the internal disk; a failure is reported on stderr and does not stop the sweep. iOS copies are not touched by the sweep: the copy's name carries the session id and the pool's stale sweep removes it at the next iOS checkout, because its session lock is not held. The flock on the resource is dropped by the kernel with the keeper, so the resource is free at once.

### Locks

A session holds one resource for its whole life: `mac-desktop` for `mac`, the first free of `sim-slot-1`, `sim-slot-2` for `ios`, the first free of `live-slot-1` to `live-slot-4`, then `shared-slot-1` to `shared-slot-4`, for `live`. It waits for it in the same line as jobs, in the same order and with the same turn rule (see Resources and locking), so agent sessions and agent jobs are interleaved by time. The keeper records `waiting` with a message that names the place, for example `Waiting for mac-desktop: 2nd in line, behind ci job 20260131-140309-a1b2c3; held by agent session 20260131-141000-d4e5f6 since 14:02…`, and `waiting_for`. A `mac` session of `com.carrelwriter` adds `For Carrel Writer, end this and start target live unless you need the real desktop.` to that message; sessions of other apps and jobs do not. When it takes the resource it goes on as before: `starting` (`Launching <bundle id>`), then `active`.

A session is in the line while its status is `waiting` and its keeper is alive (it holds `session.lock`): a session whose keeper died reads as `ended` with `keeper_died` and leaves the line at once. A client keeps the place by polling: every `session <id>` call and every `ui` call on a waiting session touches `activity` (a `ui` call then exits 75 with the place message, see `ui`). The keeper gives up the place with `start_failed` when nobody polled for 120 s or when 3600 s have passed since `submitted_at`; `session-end` and SIGTERM end a waiting session with `ended_by_client`. The keeper's one-second loop checks all of these.

A job that waits for a resource a session holds sets its message to `Waiting for mac-desktop: 1st in line; held by agent session <id> since 14:02…` and, as for any holder, ends with `lock_timeout` after `lock_wait_seconds`.

### The app

`session-start` finds the app in the job's workspace, in `<workspace>/DerivedData/Build/Products/Debug` (macOS), `.../Debug-maccatalyst` (Mac Catalyst) or `.../Debug-iphonesimulator` (iOS), by the job's platform: the `*.app` directories there, ignoring names ending in `-Runner.app` (UI test runners). One candidate is used. Several: the one named `<scheme>.app` when the job's request has a scheme, otherwise 65 listing the candidates. Its bundle identifier and executable name are read from `Contents/Info.plist` (macOS, Mac Catalyst) or `Info.plist` (iOS). macOS and Mac Catalyst: the keeper then copies the app to `<internal>/app/<Name>.app` with Homebrew `rsync -a --delete` (the copy mechanism of The test stage) and the session runs that copy: the copy's path is the app path in `state.json`, in every `macui` call and in the dead-session sweep's check that the executable is inside the app. If the copy fails, the session ends with `start_failed` and a message naming the app's path and the destination. A later build in the workspace therefore does not replace the app under a running session: build again and start a new session after changing the code. iOS: the session installs the workspace's current product from the workspace, as before; a build that runs in the workspace meanwhile can replace it before the install. A session does not take the workspace lock.

### The session's internal folder

`macui` re-executes itself with responsibility disclaimed, so it does not inherit sshd's Full Disk Access; anything it or the app it launches touches on the external volume raises a "removable volume" prompt that nobody answers, and the call blocks. So everything of a session that they touch is in `~/Library/Caches/mac-node/stage/sessions/<session-id>/` on the internal disk (`MacTestPaths.sessionStageDirectory`), which the keeper (which has sshd's access) creates before it launches the app: `app-output.log`, `home-<n>/`, `screen.png`, `type.txt` and, on macOS, `app/<Name>.app` and, with the XCTest driver, `driver/` (see The XCTest driver). This holds for both targets except the app copy and the driver, which only macOS has. Everything else of the session (`state.json`, locks, `log.txt`, `request.json`, `activity`, `logs-cursor`, `push.json`, `keeper.pid`, a live session's `appearance`) stays in `sessions/<session-id>/` on the build volume. The folder has no size cap and no eviction. It is deleted with `ConfinedDeletion` on the stage root: by the keeper at teardown after the app is stopped, by the dead-session sweep for each dead session it ends, and by `gc` (rule 8) for a crash leftover. Because it is deleted at the end of the session, `app-output.log` and the old `home-<n>/` folders are gone once the session has ended.

### The macOS data home

The app starts with its home directory redirected to `<internal>/home-<n>/` (`CFFIXED_USER_HOME`; `<internal>` is the session's internal folder), so its data is kept apart from builder's. `n` is 1 at start and is shown as `home_generation`. `launch` keeps the same home; `reset` terminates the app, switches to `home-<n+1>` (new and empty) and launches. Old homes stay in the internal folder until the session ends. Which files an app keeps there depends on how it finds its data directory. This is all a reset clears: the home directory is only what `CFFIXED_USER_HOME` points to. It does not move or clear the container of a sandboxed macOS app, `~/Library/Containers/<bundle id>/Data/...`, where such an app keeps its data, so after `reset` that app still sees its old data. An app that must start empty clears its own data, for example on a launch argument.

### Screenshots

The screenshot is first written as a PNG, `screen.png` in the session's internal folder, and encoded from there. A screenshot is a JPEG (quality 0.7), base64 in `screenshot.data`, with `mime_type` `image/jpeg`, `width`, `height` and `scale`. There is one image pixel per point, and the long edge is capped at 1280 pixels; `scale` is image pixels per point (1.0 unless capped). macOS with `macui`: the [capture area](macui.md#commands), which is the app's main window plus the popovers and sheets that meet it. Every pixel conversion (clicks, scrolls, drags, the tree's frames) uses its origin, so a popover that sticks out of the window can be clicked. Opening or closing a popover changes the area, so read a new screenshot after one. `window_resize` resizes the app's focused or main accessibility window under `macui` and the area's main window under the XCTest driver. macOS with the XCTest driver: the same area, but cut out of the screen, so a window or a notification banner in front of the app shows in the image; the driver's PNG has the screen's pixel density and is scaled down to the geometry above. iOS: the simulator screen in screen points (for example 402x874). Coordinates for `tap`, `scroll` and `swipe` are pixels of the screenshot, converted to points with the scale; a pixel outside the image is 65. The geometry is read at the time of the call, so after a resize read a new screenshot first.

### Logs

For a [live session](#live-sessions) the text is in `<internal>/harness.log`, and the harness's own lines in it are left out; the rest of this section holds for it too. `logs` returns what the app itself wrote to standard output and standard error since the last `logs` call, plus its `os_log`/`Logger` messages, which are mirrored to standard error (`OS_ACTIVITY_DT_MODE=YES`; iOS: `SIMCTL_CHILD_OS_ACTIVITY_DT_MODE`), all while launched by the session (also after a `launch` or `reset`). Not included: system logs, crash reports, anything another process wrote. The system log is not used because `log show` is denied for the builder user. The text is in `<internal>/app-output.log` (the session's internal folder); `logs-cursor`, in the session directory, holds the byte offset already returned. `--max-bytes` (default 65536) limits one call to that many bytes, cut at a character boundary; `truncated` is true when more is waiting. If the log is shorter than the cursor (it was emptied), reading starts again at 0.

### Target enforcement

The session's state records the app's path, bundle identifier, executable and, once launched, the pid (macOS) or the simulator's udid (iOS). `ui` options can never name them.

- macOS: every call to `macui` carries the pid, bundle identifier and app path, and `macui` refuses (exit 77) anything that is not that app: see macui.md. A process that exited and whose pid was reused by another program is refused, so it is never typed into or terminated. The XCTest driver gets the same three values in every request, checks the process identity with the same rule before each command and refuses (77) a click that would land on another app's window or under a notification banner (see What each action does under each driver).
- iOS: all AXe and `simctl` calls name the udid of the session's own simulator copy, a private device that the pool created for this session and that no other session or job uses. `reset` (erase) refuses a device that is not named like a pool copy or is outside the device set. There is no equivalent of macui's process guard; the isolation is the private device.

## On-disk layout

```
<root>/
  jobs/<job-id>/
    request.json  status.json  log.txt  result.json
    runner.pid  runner.lock  cancel-requested
  sessions/<session-id>/
    request.json  state.json  log.txt  session.lock  action.lock
    keeper.pid  activity  end-requested  logs-cursor  push.json
    appearance     (live sessions)
  workspaces/<workspace-id>/
    src/  DerivedData/  results/<job-id>/  meta.json  .job.lock
  locks/
    build.lock  mac-desktop.lock  sim-slot-1.lock  sim-slot-2.lock  gc.lock
    live-slot-1.lock ... live-slot-4.lock
    package-slot-1.lock  package-slot-2.lock
    uitest-slot-1.lock ... uitest-slot-4.lock  uitest-slot-wanted.lock
  live/          (watchdog-proven-<sha256>-<build>, menu-proof-<sha256>-<build>,
                 keyboard-navigation-proven-<sha256>-<build>, last-passed-macos; see Live sessions)
  packages/
    xcode/  swiftpm/
  drain          (exists only while draining)
  gc.log
  .trash/        (gc and `--clean` jobs move what they delete here; gc empties it)
  ci/            (never touched by gc)
/Volumes/Build/sims/
  Devices/       (builder's simulator device set; not under <root>, see Simulator pool)
~/Library/Caches/mac-node/stage/      (the stage root, on the internal disk; see The test stage)
  <workspace-id>/
    <product folder>/  <name>.xctestrun  DerivedData/  .last-used
  sessions/<session-id>/
    app-output.log  screen.png  type.txt  home-<n>/  app/<Name>.app
    requests.fifo  replies.jsonl  harness.log  proof-*   (live sessions)
  .trash/        (gc and eviction move what they delete here, then empty it)
<builder's temp folder>/              (see Temporary files)
  mn-b/  mn-d/  mn-p/  mn-q/
```

All `.json` files are written atomically as JSON with sorted keys and ISO 8601 dates. Clients should read through `mac-run`, not these files.

An open of a file on the build volume can fail with a permission error although the user owns the file. It has been seen once; the likely cause, not proven, is macOS privacy protection. `mac-run` therefore tries a refused open (`EPERM` or `EACCES`) of a `.json` file, a job's `log.txt` or a lock file again after 0.1, 0.4, 1 and 2 seconds, and no other error. When a later attempt succeeds it writes `mac-run: macOS refused to open <path> (errno <n>); attempt <m> opened it` to standard error. When all five attempts are refused:

- Reading a `.json` file or a log fails with `macOS refused to open <path> 5 times: errno <n>, <text>`. A refused file never counts as a missing one.
- A lock that is only asked about counts as held, and standard error (in `gc`, `gc.log`) says so, so that nothing it guards is deleted or stopped: the job or session is reported as last written, `gc` and the stage rules keep what the lock covers, its simulator copy stays, and a slot counts as busy.
- `cancel` and `session-end` do not signal a runner or keeper whose lock or pid file (`runner.pid`, `keeper.pid`) they cannot open; they fail with the message above. They have written `cancel-requested` or `end-requested` by then, so the job still ends as cancelled at its next check (between two steps, or while it waits for a lock), and the session still ends.
- Readers that ignore errors go on without the content: `status` shows a held lock without its holder, and a live session whose `request.json` cannot be read still counts as live. For what `gc` does, see [gc](#gc---dry-run---nightly----weekly---gone-workspace-id).

- `request.json`, `status.json`, `log.txt` are created by submit; `result.json` when the job ends (by the runner, or by `cancel` when no runner is left); `runner.pid` (the runner's process id) by submit; `runner.lock` is held (flock) by the live runner; `cancel-requested` is an empty marker.
- `sessions/<id>/` files (`gc` deletes the directory of a session that ended more than 14 days ago, and the folder of a job likewise: see `gc`):
  - `request.json`: `{target, app_job_id, device?, fixture?, is_keyboard_navigation_on?, client, submitted_at}`, written at creation.
  - `state.json`: the `session` output without `session_id` and `last_activity_at`; written by the keeper and by `ui` actions that change the app (its pid, the home generation).
  - `log.txt`: the keeper's own lines and its output. It never contains typed text or payloads.
  - `session.lock`: flock held by the live keeper, with the holder JSON; its liveness. `action.lock`: held by one `ui` call at a time and by the keeper during teardown. `keeper.pid`: the keeper's process id.
  - `activity`: empty; its modification time is the last activity. `end-requested`: empty marker written by `session-end`.
  - `logs-cursor`: see Logs. `push.json`: exists only during a `push` call.
  - `appearance`: live sessions only; the look last asked for with `appearance`, plain text `light` or `dark`.
  - `app-request.json`, `app-result.json`: live sessions only; the last `launch` or `terminate` asked of the keeper and its answer (see Live sessions, Quit and start again).
  - Not here but in the session's internal folder under the stage root (see The session's internal folder): `app-output.log` (see Logs), `home-<n>/` (macOS app data homes), `screen.png` (the latest screenshot before JPEG encoding), `type.txt` (exists only during a `type` call) and `app/<Name>.app` (the macOS app copy).
- `locks/*.lock` carry the holder JSON while held; lock files are never deleted.
- `src/` is the rsync target. `DerivedData/` and `results/` are runner outputs. `.job.lock` is the workspace lock.

### Id formats

- Job id: `YYYYMMDD-HHMMSS-xxxxxx`: UTC time of submission plus six lowercase hex digits (e.g. `20260131-140309-a1b2c3`). Ids sort by submission time.
- Workspace id: the first 16 hex digits of the SHA-256 of the VM source path (the `--source-path` string, UTF-8).

### request.json

```json
{
  "workspace_id": "1a2b3c4d5e6f7a8b", "action": "test", "platform": "macos", "kind": "unit",
  "subdir": "App", "scheme": "App",
  "only": ["AppTests/Login"], "include_performance": false, "clean": true, "test_timeout_seconds": 120, "client": "agent",
  "lock_wait_seconds": 3600, "submitted_at": "2026-01-31T14:03:09Z"
}
```

`kind`, `subdir`, `workspace_file`, `project`, `scheme`, `device`, `test_timeout_seconds` are omitted when not given, and so is `clean` unless it is true (a file without it reads as false). `only` is always an array.

### status.json

```json
{ "state": "finished", "message": "Tests failed", "updated_at": "2026-01-31T14:09:00Z", "outcome": "tests_failed", "exit_code": 1 }
```

`outcome` and `exit_code` only when terminal. While the job waits for a lock the status also has `waiting_for`, the names of the locks it would take (`["sim-slot-1", "sim-slot-2"]`, `["build"]`, `["workspace 1a2b3c4d5e6f7a8b"]`); every other status omits it. It is how the waiting jobs know each other's place in line (see Resources and locking).

### result.json

```json
{ "outcome": "tests_failed", "exit_code": 1, "results_directory": "/Volumes/Build/mac-test/workspaces/1a2b3c4d5e6f7a8b/results/20260131-140309-a1b2c3", "finished_at": "2026-01-31T14:09:00Z" }
```

### meta.json

```json
{
  "source_path": "/home/agent/app", "branch": "main",
  "created_at": "2026-01-30T09:00:00Z", "last_used_at": "2026-01-31T14:03:09Z",
  "last_result": { "job_id": "...", "action": "test", "platform": "macos", "kind": "unit", "outcome": "passed", "finished_at": "2026-01-31T09:10:00Z" },
  "client": "ci"
}
```

`branch`, `last_result`, `last_result.kind` and `client` are omitted when absent; a workspace without `client` belongs to `agent`.

### Results directory

`<workspace>/results/<job-id>/` contains `summary.json`, `build.xcresult`, `test.xcresult`, `attachments/`, and for package tests xunit XML files. After a [screen lookup re-run](#screen-lookup-re-run) it also holds `test-retry.xcresult` and `attachments-retry/`.

`summary.json`:

```json
{
  "counts": { "total": 10, "passed": 8, "failed": 1, "skipped": 1, "expected_failures": 0 },
  "failures": [ { "test": "Class/testName()", "target": "AppTests", "message": "...", "file": "File.swift", "line": 12 } ],
  "build_errors": [ { "message": "...", "file": "File.swift", "line": 3 } ],
  "log_excerpt": [ "line", "line" ],
  "failure_screenshots": [ "attachments/shot.png" ],
  "failure_previews": [ "attachments/previews/1.jpg" ],
  "warnings": [ "Windows left open by the tests: Finder +2" ]
}
```

- `counts` is omitted when no tests ran (build jobs, or a test job that failed before testing).
- In `failures`, `target`, `file`, `line` are optional; in `build_errors`, `file` and `line` are optional.
- `failure_screenshots` are paths relative to the results directory. For UI tests these are usually screen recordings (`.mp4`), since Xcode records the screen during UI tests; images (`.png`, `.jpg`, `.heic`) appear when a test attaches them.
- `failure_previews` are JPEG previews of the first failure screenshots, at most 4, long edge at most 1024 pixels (the last frame for recordings), as paths relative to the results directory. Omitted when there are none.
- `warnings` are lines about things that did not fail the job: windows left open by the tests (see [Desktop preparation](#desktop-preparation)), and tests re-run after the display changed with the display IDs seen (see [Screen lookup re-run](#screen-lookup-re-run)). Omitted when there are none. `mac_results` returns it inside `summary`; the CLI prints each as `WARNING <line>`.

### Screen lookup re-run

A macOS `ui` or `all` run can fail many tests at once with `Failed to look up screen 26: Failed to match screen with displayID 26.`: the Mac has a dummy display plug, and a Screen Sharing connect gives the Mac a new main display (a new ID) while `xcodebuild` is running. Every later test in that run fails; a new `xcodebuild` run passes. So `mac-run` re-runs those tests once.

- Which: after the first `test-without-building`, a test is re-run when every failure message it has, read from `test.xcresult`, is exactly `Failed to look up screen <digits>: Failed to match screen with displayID <digits>.` (the final dot is optional). A test with any other failure message stands as failed and is not re-run. iOS, unit and package runs are never re-run.
- How: one more `test-without-building` of the same staged `.xctestrun` and destination, with `-only-testing:` for exactly those tests (no `-skip-testing:`), and the result bundle `test-retry.xcresult`. The job keeps `mac-desktop` and the stage, and prepares the desktop as before the first run (stops what is left in the stage, refuses a system dialog, hides the other apps; the window counts are not read again). A system dialog skips the re-run (logged as `Not re-running: ...`) and the first run stands. It never runs a second time, whatever the re-run reports. A run that hits a display change can take up to about twice as long; there is no cap.
- Reading the re-run: each re-run test's result (passed, failed, skipped) comes from `test-retry.xcresult`'s tests tree. The re-run is read only if its counts, failures and per-test results could be read, its `total` equals the number of re-run tests, and every re-run test appears in its tree. Otherwise the first run stands in full, the job log says `The re-run of N tests could not be read; the first run stands` and `warnings` says the same. The same happens when the re-run cannot be started or fails; a cancel or SIGTERM during it ends the job as usual, with the first run's results in the summary.
- Result: a re-run test passes only if the tree shows it passed. `counts` are the first run's with the re-run's added (`passed`, `skipped`, `expected_failures` and `failed` from the re-run; `total` stays the first run's; `failed` loses the re-run tests first, and a negative result means the re-run is not read). `failures` are the first run's failures of the other tests followed by the re-run's. `failure_screenshots` and `failure_previews` are the first run's attachments of the other tests (an attachment with no test name, or a name that fits more than one failed test, stays) followed by the re-run's, which are exported to `attachments-retry/`. Summary paths therefore point to `attachments/` for the first run and `attachments-retry/` for the re-run. Both result bundles stay in the results directory.
- Exit status: the re-run's replaces the first run's only when the re-run tests are exactly the first run's failed tests, the first run's `failed` equals their number, its `total` equals `passed + failed + skipped + expected_failures`, and its `total` equals the number of tests the run was expected to execute (the tests `-enumerate-tests` lists, limited to the `-only-testing:` selection and without the `-skip-testing:` ones; a bundle that did not load leaves its tests out of `total`). When the enumeration failed the expected number is unknown and the first run's exit status stands. Otherwise the first run's exit status stands, so a failure the retried tests do not explain is never turned into a pass. The job's outcome still follows the combined `failed` count.
- Report: after the re-run, the job log gets `[mac-run] Re-ran N tests that failed to look up screen <ids> (the display changed during the run)`, and `warnings` gets one entry naming the tests, how many passed, failed again and were skipped in the re-run, and the two bundles.
- Display IDs: for every macOS `ui` or `all` run, `mac-run` collects the distinct display IDs from the `xcodebuild` output in the job log (only lines like `[DisplayManager] Found 1 displays containing rect (...): [26]` that list exactly one display) and from the screen lookup failure messages. With more than one it logs `[mac-run] Display IDs seen during the run: 2, 26` and adds `Display IDs seen during the run: 2, 26` as its own entry in `warnings`. It calls no CGDisplay API.

## Resources and locking

Locks are flock files under `locks/` (the kernel drops them when a process dies). The global resources are `build`, `mac-desktop`, `sim-slot-1`, `sim-slot-2`, `live-slot-1` to `live-slot-4`, `package-slot-1`, `package-slot-2`, `uitest-slot-1` to `uitest-slot-4`, `shared-slot-1` to `shared-slot-4`.

- A job holds its workspace lock (`workspaces/<id>/.job.lock`) for its whole run, so two jobs never run in one workspace at once.
- The build phase holds `build` (for `build`, `build-for-testing` and `swift build --build-tests`).
- For the test phase the job releases `build` and takes `mac-desktop` (every macOS `xcodebuild` test kind) or a free `sim-slot` (iOS simulator). A package test job takes a free `package-slot` (see [Package tests](#package-tests)). A `hidden-ui` job takes a `uitest-slot` or a `shared-slot` for each running test, without a line (see [Hidden UI tests](#hidden-ui-tests)).
- A job never holds two global resources at once. (A `hidden-ui` job holds one slot per running test. `sims-setup` is the exception: it holds both sim slots. The weekly package wipe of `gc` holds `build` and both package slots.)
- A UI session keeper holds one global resource for the whole session (`mac-desktop`, a `sim-slot`, a `live-slot` or a `shared-slot`), after waiting for it in the same line as the jobs (see UI sessions, Locks). A job and a session therefore exclude each other on `mac-desktop` and on a slot.
- A job that cannot get a lock polls for it, in a line. UI sessions wait in the same line (see UI sessions, Locks), with their request's `submitted_at`; what follows holds for them too, with `waiting` and the keeper's `session.lock` in place of `waiting_for_lock` and `runner.lock`. The jobs waiting for the same lock form the line, ordered by `submitted_at`, then by id, where a CI job counts as submitted 15 minutes earlier than its `submitted_at` (the CI head start, a fixed constant: going first always would keep an agent behind a whole burst of CI runs and past its wait limit). When a job or a session takes a lock, it writes one line to its log, such as `[mac-run] Took mac-desktop at 14:02:11 after 12m 30s in line.`, with the time counted from when it began waiting for that lock. A job is in the line while its status is `waiting_for_lock` with a `waiting_for` that shares a lock name with the one it waits for, and its runner is alive (it holds `runner.lock`): a runner that crashed, and a job that ended, timed out or was cancelled, leaves the line at once. A waiter tries the lock only when it is its turn: when no live waiter is ahead of it, or when fewer waiters are ahead than the job has free candidate locks (with the two sim slots the second in line also tries when both slots are free). Otherwise it leaves a free lock alone, so the order holds even though the waiters poll at different moments. A job that is not yet in the line and has nobody ahead tries at once. Its message names its place, for example `Waiting for mac-desktop: 2nd in line, behind ci job <id>; held by agent session <id> since HH:MM…` (the holder part is left out when the lock is free; for the sim slots the lock is `sim-slot-1 or sim-slot-2` and the holder is the first slot's). The wait is one budget: every lock the job takes (the workspace lock, `build`, then `mac-desktop`, a `sim-slot` or a `package-slot`) shares the deadline `submitted_at + lock_wait_seconds`, so time spent waiting for one lock, or queued before the runner started, is not available to the next. When the deadline has passed, the job ends with outcome `lock_timeout`.
- Performance tests (test names containing `Performance`) are skipped unless `--include-performance` is given.
- UI tests (`--kind ui` and the UI part of `all`, on both platforms) run with a per-test time limit: `-test-timeouts-enabled YES -default-test-execution-time-allowance <N> -maximum-test-execution-time-allowance 600`, where N is `--test-timeout` (default 300). A test that runs longer fails by name in the results summary, with xcresult's timeout message as the failure message. xcodebuild rounds the allowance up to whole minutes. `all` runs unit and UI tests in one xcodebuild invocation, so its limit covers the unit tests too. `unit` runs get no limit: a hanging unit test is rare, and a one-minute granularity suits UI tests. A `package` test run has one limit for the whole run (see [Package tests](#package-tests)).
- macOS UI and `all` test kinds run serially (no parallel testing); macOS unit tests may run in parallel. iOS simulator tests always run serially (`-parallel-testing-enabled NO`): parallel testing would clone the destination into `~/Library/Developer/XCTestDevices`, outside the simulator pool.
- An iOS test job holds its sim slot for the whole test phase, and runs on a simulator copy that the pool creates after the slot is taken and removes before the slot is released (see Simulator pool).
- `build-for-testing` on `macos` (every test kind, so the workspace's test builds stay incremental with each other) also passes `GCC_GENERATE_DEBUGGING_SYMBOLS=NO`, so the products carry no debug map. Otherwise the UI test runner, which runs from the internal stage, would read the object files in `DerivedData` on `/Volumes/Build` to symbolicate the call stack of a failure, and macOS would show a removable-volume prompt that nobody answers. Failure files and lines in the results come from the paths XCTest records, not from debug info. As a result crash logs of macOS UI test runs lack line numbers. iOS test builds and `--action build` do not get the setting.
- `ios-sim` builds and test builds pass `ARCHS=arm64` on the command line, so nothing is built for x86_64. No project setting is changed. A project that sets `EXCLUDED_ARCHS=arm64` for the simulator has no architecture left to build.
- xcodebuild runs with signing overridden: macOS ad-hoc (`CODE_SIGN_IDENTITY=-`, manual style, empty team and provisioning profile), iOS simulator `CODE_SIGNING_ALLOWED=NO`. Mac Catalyst signs as macOS does.
- A `mac-catalyst` build passes no `-destination`, because a project that does not list Mac Catalyst has none. It passes `-sdk macosx SDK_VARIANT=iosmac SUPPORTS_MACCATALYST=YES INFOPLIST_KEY_UIApplicationSceneManifest_Generation=YES INFOPLIST_KEY_UIApplicationSupportsIndirectInputEvents=YES ARCHS=arm64`; no project setting is changed, and the app's sources must compile for Catalyst. `SDK_VARIANT` is not a documented command-line setting: if an Xcode update drops it, the product is a native macOS app, so after the build `mac-run` reads the build settings, and the job ends with `build_failed` unless they name a Mac Catalyst app that exists.

## Desktop preparation

macOS UI work runs on builder's real desktop, so other apps and their windows can be in the way (a Terminal in front, a Settings window over the app's). Before such work `mac-run` hides them.

- What: every regular app (activation policy `.regular`) that is not hidden yet and owns a normal window (layer 0, at least 100 points on a side) on screen, Finder included when it has one, is hidden with `NSRunningApplication.hide()`. The app under test is skipped when it is known (matched by bundle identifier). After 1 s `mac-run` reads each app's `isHidden` again, because `hide()`'s return value is not reliable. It logs `Hid Terminal (pid 996), System Settings (pid 17843)` and, for an app that is still visible, `Could not hide <name> (pid <n>)`. Nothing is logged when there is nothing to hide.
- When, in a test run: for `ui` and `all` jobs on `macos`, once, after the job holds `mac-desktop` and before `test-without-building` (and again before the [screen lookup re-run](#screen-lookup-re-run), if there is one). The app under test is not running yet, so nothing is skipped. Nothing is done while the tests run, so a window a test opens itself is not hidden. The lines go to the job log.
- When, in a session (`--target mac`): after every `macui launch`, that is at session start and in the relaunch done by `ui launch` and `ui reset`. After hiding, `mac-run` activates the app (brings it to the front), then polls the window list every 0.5 s for up to 10 s until the app's pid owns a normal window (layer 0, at least 100 points on a side) on screen, so the next screenshot shows it. The window list (`CGWindowListCopyWindowInfo`) needs no permission, so this works under both drivers. On timeout it logs `<bundle id> had no window on screen after 10 s; continuing` and the launch carries on. The lines go to the session log.
- Before the tests, in a macOS UI test run, and at macOS session start (after the keeper holds `mac-desktop`, before it launches the app): every process whose executable (symlinks resolved) is anywhere inside the stage root `~/Library/Caches/mac-node/stage/` (every workspace stage and every session folder) is [stopped](#stopping-processes) (logged as `Stopped <name> (pid <n>), still running from stage`). With `mac-desktop` held, nothing there can legitimately be running, and a leftover copy of the app under test (from an earlier run or session) would sit in front of the new one and take the clicks. The folders of live sessions whose keeper is alive, and the `hidden-ui` folder of each workspace in a job, are left alone: their hidden copies run without the desktop. Nothing outside the stage root is touched and a failure to stop is never a failure of the job or session.
- After the tests, in a macOS UI test run: every process whose executable (symlinks resolved) is inside the job's test stage is [stopped](#stopping-processes) and logged as `Stopped MacNodeFixture (pid 22469), still running from <the stage folder name>`. XCUITest starts the app through LaunchServices, so it would otherwise outlive the run. This happens on pass, fail, error and cancel (SIGTERM) but not when `cancel` has to send SIGKILL; nothing outside the stage is touched and a failure to stop is never a job failure.
- Windows left open, in a macOS UI test run: `mac-run` reads how many normal windows (layer 0) each app owns, with `CGWindowListCopyWindowInfo` and `.optionAll` (no permission needed), once before it hides the other apps and once after the tests, after the app under test was stopped. `.optionAll` also lists the windows of hidden apps and minimized windows, which `.optionOnScreenOnly` would not; windows under 100 points on a side are ignored because the system keeps menu-bar strips and 64x64 helpers off screen. An app that owns more windows after than before is named with the difference, one entry per app, sorted by name: `Windows left open by the tests: Finder +2`. The line goes to the job log and to `warnings` in `summary.json`. Window titles are not readable without Screen Recording, so only the app and the count are known. `mac-run` never closes another app's windows, and a run that ends by an error before the tests finish reports nothing.
- Never: apart from that, an app is never quit, and nothing is unhidden afterwards. Hiding apps never fails a job or a session; what goes wrong there is logged. Only a system dialog or the out-of-memory window fails the work, as described next.
- A system dialog (a privacy prompt shown by `UserNotificationCenter`) cannot be hidden, and `mac-run` never clicks or dismisses it. It swallows clicks meant for the app, so work fails fast instead: before the desktop is prepared in a macOS UI test run, and before every `macui launch` of a session (start, `ui launch`, `ui reset`), a `UserNotificationCenter` window on screen fails the job with outcome `error` (exit 70, tests not started), or the session start or the action (exit 70), with `A system dialog (UserNotificationCenter) is on builder's desktop at <x>,<y> <w>x<h>; someone at the Mac must answer it (for macui's screen-capture alert: Allow). Nothing was clicked.` Nothing is launched. Someone at the Mac must answer it; `doctor` warns about it too.
- The out-of-memory window "Force Quit Applications" fails the same work the same way, and `doctor` warns about it. It counts as that window when `loginwindow` owns it, it is on screen and it is 392 by 458 points (within 4), on any window level; other `loginwindow` windows, such as those for restart, log out and the lock screen, do not count. The size comes from earlier test logs; the match has not been checked against the open window. The message is `A loginwindow dialog, normally the out-of-memory window "Force Quit Applications", is on builder's desktop at <x>,<y> <w>x<h>; the owner must close it at the Mac. Nothing was clicked.`

## Temporary files

Test runs must not fill the internal disk, whatever the tests name their files.

- **Temp folders.** A process with `DIRHELPER_USER_DIR_SUFFIX=<name>` in its environment gets `<builder's temp folder>/<name>/` as its user temp folder (and `<cache folder>/<name>/` as its cache folder); `TMPDIR` does not do that. `mac-run` uses one fixed name per exclusive resource, so two running jobs never share one. The names are short because a socket at `<temp folder>/<UUID>.sock` must fit in the 104 bytes of a Unix socket path:
  - `mn-b` for the tools run under the `build` lock (`build`, `build-for-testing`, `swift build --build-tests`);
  - `mn-d` for macOS test runs and XCTest driver sessions, which hold `mac-desktop`;
  - `mn-p` and `mn-q` for the package test run (`swift test --skip-build`) that holds `package-slot-1` or `package-slot-2`.

  The tools also get `TEST_RUNNER_DIRHELPER_USER_DIR_SUFFIX`, which `xcodebuild` hands on to the test processes, and macOS UI runs add the variable to `UITargetAppEnvironmentVariables` in the staged `.xctestrun`, because the app under test does not inherit the environment. iOS simulator tests get nothing. The app of a UI session is launched without it.
- **Emptying.** While the lock is held, the folder's contents are deleted before and after the job or session, through [the confined delete routine](#the-confined-delete-routine). A failure is logged and does not change the outcome. macOS does not let builder remove such a folder itself, so the names are reused. The suffixed cache folder is left alone: it is a reusable cache. Nothing is deleted directly in builder's temp folder, which holds live files of macOS services and runner sockets.
- **Derived data.** Every `test-without-building` passes `-derivedDataPath`, without which each run adds a folder to `~/Library/Developer/Xcode/DerivedData`. macOS UI runs use `DerivedData/` in the job's stage (the build volume would raise a privacy prompt), which the next staging deletes and stage eviction covers. Other test runs use the workspace's `DerivedData`, and the XCTest driver `driver/DerivedData` in the session's internal folder.
- **Limits.** Apple does not document the variable; if a macOS release stops honouring it, files pile up in the temp folder again and `doctor`'s `internal-disk` check is the backstop. Sandboxed processes ignore it: see Old test files.
- **Old test files.** A sandboxed app, a UI test runner and `testmanagerd` keep files that nothing else removes. Every macOS UI test job (`ui` and `all`) and every macOS session deletes them as it ends, whatever its result, once its test processes and app are stopped and while it still holds `mac-desktop`. It deletes the direct entries, whatever their name, that were last modified more than 24 hours ago (a folder's own modification time counts, not that of what is in it) in:
  - `~/Library/Daemon Containers/<uuid>/Data/tmp/Attachments` of `testmanagerd`: the container whose `.com.apple.containermanagerd.metadata.plist` has `MCMMetadataIdentifier` `com.apple.testmanagerd`;
  - `~/Library/Containers/<bundle id>/Data/tmp` of every app in a product folder of a test stage, UI test runners (`<id>.xctrunner`) included, and in a session also of the session's app. The id comes from the client's build, so only `[A-Za-z0-9.-]+` other than `.` and `..` is used.

  What an earlier deletion moved into a folder's `.trash` and could not unlink counts as such entries and is deleted too. Each cleaned folder is a line in the job's or session's log and in `gc.log` (`delete rule=test-file-cleanup path=~/<path> reason=<n> entries older than 24 hours`); a `hidden-ui` job's log instead gets one line with the total for its copies (`Deleted from the hidden copies: <n> entries older than 24 hours`), and the errors. A symbolic link anywhere below the home folder is refused. A folder that cannot be read or deleted from is logged, the others are still cleaned, and the outcome does not change. A live session does not use these places. While it holds `live-slot-N` or a shared slot, it deletes, as it ends, the entries over 24 hours old in `~/Library/Containers/com.carrelwriter.live-N/Data/tmp` (N 5 to 8 for `shared-slot-1` to `-4`), by the same rules.

  Every `hidden-ui` job that got as far as preparing its copies (not one that ended while building) cleans those of UI tests as it ends, whatever its result, once its own copies are stopped and their stage folder is removed. It takes each of `uitest-slot-1` to `-4` and `shared-slot-1` to `-4` in turn without waiting, skips a held one, and a shared one while a live session waits for a slot, and, holding it, deletes by the same rules in `~/Library/Containers/com.carrelwriter.uitest-N/Data/tmp`. Its state message is `Deleting old test data of the hidden copies`. A cancelled job cleans no further slot; the next job does.

  In the `tmp` folder of a copy, live or UI test, the harness's `harness-saved` and `harness-provided` folders get new folders for each copy or save, so their own times stay new. The entries over 24 hours old inside each of them are deleted too.

  An app's container is found only while some stage holds the app (only macOS UI runs stage) or during its own session. Nothing cleans up for a runner or keeper that was killed; the next one that cleans the same place does.

## The test stage

A macOS UI test runner built into `DerivedData` on `/Volumes/Build` asks macOS for access to a removable volume once per build and hangs until someone answers. A runner copied to the internal disk does not ask. So for macOS `ui` and `all` test jobs, the runner copies the test products to a stage and runs the tests from there. Unit and package tests and iOS simulator tests run in place.

- Where: `~/Library/Caches/mac-node/stage/<workspace-id>/`, one stage per workspace. It holds the product folders that the `.xctestrun` names (for example `Debug/`), the `.xctestrun` (with the variable of [Temporary files](#temporary-files) added), the run's `DerivedData/`, and an empty `.last-used` file whose modification time is the stage's last use.
- When: after the build, inside the job's workspace lock. Both the test enumeration and `test-without-building` use the staged `.xctestrun`.
- Desktop: on the same jobs the runner hides the other apps before the tests start; see [Desktop preparation](#desktop-preparation).
- Kept and synced: the stage stays after the job and the next job updates it with Homebrew `rsync -a --delete --delete-excluded`, so unchanged files are not copied again and product folders or `.xctestrun` files that the new build no longer has are removed. `.last-used` is rewritten after each copy.
- Eviction: before copying, the runner evicts the stages of other workspaces, least recently used first (a stage without `.last-used` is the oldest), until staging leaves at least 20 GB free on the internal disk and all stages together are at most 20 GB. A stage whose workspace lock is held is left out of the plan; one whose lock is taken after the plan is made is kept and logged. Each eviction is logged in the job log and in `gc.log` (`rule=stage-eviction`).
- Refusals: the job ends with outcome `error` when the products alone are larger than the 20 GB cap, or when evicting every other stage still would not leave 20 GB free. The message names the free space and the floor.
- A `hidden-ui` job keeps its copies and test bundles in the workspace's `hidden-ui/` folder of the stage and removes it when it ends.
- The stage root also holds `sessions/`, one folder per UI session (see The session's internal folder). It is not a workspace stage: eviction, the stage rules of `gc` and `stage_bytes` consider only folders named like a workspace id, so they ignore it.
- `gc` also prunes stages (see `gc`, rules 6 and 7) and removes the session folders of ended sessions (rule 8); `status` reports `internal_disk_free_bytes` and `stage_bytes`; `doctor` has the `internal-disk` check.

## Simulator pool

iOS simulator tests and iOS UI sessions never run on a long-lived device. After a job or a session holds a sim slot, the pool gives it a fresh copy of a golden simulator and takes the copy back before the slot is released.

### Where devices live

The pool only works in a device set whose real path (after resolving symlinks) is under `/Volumes/Build/sims`. Before any `simctl` call it checks that, and when the set is missing or elsewhere it refuses with a message saying so, so the job fails (outcome `error`, exit 70) without touching a simulator. Until the owner has moved the set, every iOS test job and `sims-setup` fail with that message. `/Volumes/Build/sims` itself must be a real directory: if it is a symlink the pool refuses to use it.

Production uses builder's default device set, `~/Library/Developer/CoreSimulator/Devices`, without `--set`, because `xcodebuild` can only target devices of the default set. The owner relocates it to `/Volumes/Build/sims/Devices` (the default path becomes a symlink to it) and lets CoreSimulatorService access `/Volumes/Build`. The alternative is a custom set, `/Volumes/Build/sims` with `simctl --set` on every call; it would need an `xcodebuild` that can target a custom set.

### Goldens

A golden is a device that is only cloned, never booted by a job. There are two, both on the newest available generic iOS runtime (device-specific runtimes such as `iOS-27-2-iPhone19-4` never count):

| Model | Name | Used for |
| --- | --- | --- |
| iPhone 17 | `mac-node golden iPhone 17` | The default device (`iphone`). iPhone 17 is the current standard (non-Pro) iPhone in Xcode 27.2; there is no plain iPhone 18 device type |
| iPad (A16) | `mac-node golden iPad (A16)` | `ipad`; the standard base iPad |

`mac-run sims-setup` creates them, boots each once so the first-boot setup is done before any clone is made, and shuts them down. A golden is deleted only by `sims-setup`, and only when it is replaced because it is on an older runtime than the newest one. A golden left booted by an interrupted setup is shut down again by `sims-setup` and reported as unchanged. An outdated golden is only deleted when its data path is inside the device set; otherwise `sims-setup` stops with an error. A job never creates, deletes or modifies a golden; a job whose golden is missing fails with a message pointing to `sims-setup`.

### Copies

A copy is named `mac-node copy <slot> job <job id>`, for example `mac-node copy sim-slot-1 job 20260131-140309-a1b2c3`, or, for a UI session, `mac-node copy <slot> session <session id>`. The name is the only record of which slot and owner a copy belongs to. A device is treated as a pool copy only when its name has exactly one of these forms.

For a golden model the copy is made with `simctl clone`; for any other supported model it is a fresh `simctl create` on the newest runtime.

### Lifecycle

slot lock, sweep stale copies, clone (or create), boot, test, shutdown, delete, release the slot lock. The job log says `Using simulator <copy name> (<udid>), a copy of <model>`; the enumeration of tests and `test-without-building` use `-destination id=<udid>`. The copy is checked in on every path: tests that fail, a cancel and SIGTERM. Check-in never fails the job: a copy that cannot be removed is logged and left for a later sweep. The build phase keeps the generic iOS destination and uses no simulator.

### Stale copies

A copy is stale when its owner is gone: for a job copy, the runner lock of the job in its name is not held (the runner was killed by SIGKILL from `cancel`, a crash, a reboot); for a session copy, `session.lock` of the session in its name is not held (its keeper died). The sweep is best-effort: a stale copy that cannot be deleted is logged and left for the next sweep, and the checkout goes on (a timeout of the simulator service still fails it). The sweep removes stale copies at the start of every checkout on either slot, so a copy left by a killed job disappears at the next iOS test job. `cancel` does not sweep, because a stuck simulator service would overrun its time limit. `reap`, which the VM runs every 10 minutes, removes them too.

### Erase

`erase` wipes a copy's data for an iOS session's `reset`: `simctl shutdown` (a failure is logged, the device may already be shut down), `simctl erase`, then `simctl bootstatus -b` with the boot timeout. It refuses a device that is not named like a pool copy, is not in the device set, or whose data path is outside the device set. Erasing removes everything on the copy, including settings made by `set-location`, `grant` and `appearance`.

### Deletion safety

Only `simctl delete` is used, never `rm`, and only for a device that is named like a pool copy and whose data path resolves inside the device set. Anything else is refused and logged.

### Timeouts and a stuck simulator service

Every `simctl` call has a timeout: 60 s, and 300 s for the boot. A call that times out is killed, and the job fails with outcome `error` and a message starting `The simulator service is not responding: simctl <subcommand> did not finish within <N> s`. builder's CoreSimulatorService is then stuck and must be restarted before iOS jobs can run.

## Tools beside mac-run

`macui` (see macui.md), the XCTest driver folder `xcdriver/` (`MacNodeXCDriver.xctestrun` and the products it names in `Release/`; built by `scripts/build-xcdriver.sh <output-dir>`, which refuses an existing directory; `make dist` builds it into `dist/mac/xcdriver` and `install/mac.sh` installs it with the rest of `dist/mac`, root-owned, the way it installs `AXe/`; `doctor` checks it as `xcdriver`) and the AXe payload directory `AXe/` (containing `axe`, its `Frameworks/` and resource bundle) are found in the directory of mac-run's real executable (symlinks resolved), never through PATH or the environment. A development build links `AXe` to a fetched payload.

The AXe release that iOS sessions use is pinned in `Sources/MacRunCore/AXePin.swift`: version `2.2.0`, with the url and sha256 (`456772eeec29cc3a4bcdf7f8fa46dfea39aa5e21350feea027e7e7c2f1c76922`) of its release archive. `scripts/fetch-axe.sh <dest-dir>` reads that pin, downloads the archive, checks the sha256 before unpacking (a mismatch exits non-zero and unpacks nothing), unpacks it into the new directory `<dest-dir>` (which must be inside `$HOME/mac-node-dev`), and signs the frameworks and `axe` ad hoc. It touches nothing else. When an iOS session starts, the keeper runs `AXe/axe --version` (20 s timeout) and the session ends with `start_failed` unless the output names the pinned version. AXe is only executed, never linked.

## Reserved

- Exit code 4 belongs to the client ("Mac unreachable").
