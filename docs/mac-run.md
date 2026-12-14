# mac-run

Contract of the `mac-run` command line. Clients (the MCP server, the CLI, CI on the Mac) are written against this document.


## Overview

`mac-run` runs on the Mac mini and queues Xcode builds and tests for agents on a Linux VM. A client:

1. Syncs sources with rsync into `<root>/workspaces/` and learns the path from `workspace-init`.
2. Calls `mac-run submit`, which returns a job id immediately.
3. Polls `mac-run job` (or streams it with `--follow`) and finally reads `mac-run results`.

The root is `/Volumes/Build/mac-test`. Every path below is relative to it unless it starts with `/`.

Jobs run detached from SSH: submit spawns `mac-run run-job <id>` as a new session leader with its output appended to the job's `log.txt`, so dropping the SSH connection never affects a job. The runner's pid is stored in `runner.pid` in the job directory. launchd is not used because jobs started in its GUI domain cannot access the external build volume (macOS privacy protection), while processes started from an SSH session can.

### How clients reach it

Clients use SSH with a forced command, `mac-node-dispatch`. It allows exactly these commands:

- `mac-run <subcommand>` with subcommand one of `workspace-init`, `submit`, `job`, `results`, `cancel`, `status`. `run-job` is internal and refused.
- `rsync --server ...`, executed through `rrsync` restricted to `<root>/workspaces/`. The rrsync is a copy configured to run Homebrew's rsync 3.5.2 (see `scripts/configure-rrsync.sh`; stock rrsync runs Apple's openrsync, which rejects options Homebrew clients send).

`mac-run` is always the executable beside `mac-node-dispatch`; its path is never taken from argv or PATH.

Tools on the Mac: Xcode 27.2, Homebrew rsync 3.5.2.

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

`job --follow` is the exception: it exits with the job's exit code (see Outcomes). Exit code 4 is reserved for the client's own "Mac unreachable"; `mac-run` never uses it. The `ssh` client itself exits 255 when the connection fails.

### Value rules

Free-form values are `--scheme`, `--device`, each `--only`, `--workspace-file`, `--project`, `--subdir`, `--branch`, `--source-path`. Each is rejected with exit 65 when it is empty, starts with `-`, or contains NUL, `\n` or `\r`. Additionally:

- `--source-path` must be absolute (start with `/`).
- `--subdir`, `--workspace-file`, `--project` must be relative (no leading `/`) and have no `..` component. If the path already exists in the workspace's `src/`, submit also resolves it (following symlinks) and rejects it if it leaves `src/`. Paths that do not exist yet are only checked syntactically; the runner checks again when it runs.
- Option values are always the next argument, even if it starts with `-`; that is how `--scheme -evil` is reported as a bad value rather than a missing one.

## Subcommands

### `workspace-init --source-path <abs> [--branch <name>]`

Creates (or looks up) the workspace for a source directory on the VM. Idempotent: an existing workspace keeps its `created_at`, `last_result` and `source_path`; `last_used_at` is updated and `branch` is replaced when `--branch` is given.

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
submit --workspace <id> --action build|test --platform macos|ios-sim
       [--kind package|unit|ui|all] [--subdir <rel>]
       [--workspace-file <rel> | --project <rel>] [--scheme S] [--device D]
       [--only <Target[/Class[/method]]>]... [--include-performance]
       [--client agent|ci] [--lock-wait-seconds N]
```

| Option | Required | Default | Constraint |
| --- | --- | --- | --- |
| `--workspace` | yes | | 16 hex digits of an existing workspace, else 65 |
| `--action` | yes | | `build` or `test` |
| `--platform` | yes | | `macos` or `ios-sim` |
| `--kind` | for `test` | | `package`, `unit`, `ui`, `all`. Rejected (65) for `build`; missing for `test` is a usage error (64) |
| `--subdir` | no | `src/` itself | relative path inside `src/` that is the project (or package) directory |
| `--workspace-file` | no | autodetected | relative to `src/` (not to `--subdir`); mutually exclusive with `--project` |
| `--project` | no | autodetected | relative to `src/` (not to `--subdir`); mutually exclusive with `--workspace-file` |
| `--scheme` | no | autodetected | |
| `--device` | no | runner picks an iPhone simulator | only with `--platform ios-sim` |
| `--only` | no | none | repeatable; `Target`, `Target/Class` or `Target/Class/method`. Overrides what `--kind` would select |
| `--include-performance` | no | off | flag, takes no value |
| `--client` | no | `agent` | `agent` or `ci` |
| `--lock-wait-seconds` | no | 1200 | whole number 0 to 7200 |

`--kind package` runs `swift test` and requires `--platform macos` and none of `--workspace-file`, `--project`, `--scheme`, `--device`, `--only` (all 65). It passes `--parallel` because SwiftPM writes XCTest results to `--xunit-output` only in parallel mode; Swift Testing results go to `xunit-swift-testing.xml` next to it.

Submit validates, checks that the workspace exists, creates the job (`queued`), and starts the runner process. If starting fails, the job is set to `failed` (outcome `error`, exit code 70, message containing the spawn error) and submit exits 70. A drain flag (`<root>/drain`, see Reserved) will make submit refuse; not implemented yet.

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
mac-run: job <id> <state>: <outcome> (exit <code>)
```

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
  "results_directory": "/Volumes/Build/mac-test/workspaces/1a2b3c4d5e6f7a8b/results/20260131-140309-a1b2c3",
  "summary": { "...": "see summary.json" }
}
```

- `workspace_id`: the job's workspace, from its `request.json`; always present.
- `outcome`, `exit_code`: only for terminal jobs. `results_directory` (absolute path): only when the job has a `result.json`.
- `summary`: the job's `summary.json` object, passed through unchanged; `null` while the job is not terminal or if the runner wrote none. A non-terminal job is not an error (exit 0).

### `cancel <id>`

A terminal job is returned unchanged and nothing else happens. Otherwise: create `cancel-requested`, send SIGTERM to the runner's process group (only while its `runner.lock` is held), then wait up to 25 s (polling 0.5 s) for a terminal state. If the job is still not terminal after 20 s and the runner lock is still held, send SIGKILL to the process group once. If the runner is not alive (its `runner.lock` is not held) and the job is still not terminal, `mac-run` writes status `cancelled` (outcome `cancelled`, exit code 5, message "Cancelled before the runner finished") and a `result.json`.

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
    { "name": "build", "holder": { "job_id": "20260131-140309-a1b2c3", "client": "agent", "since": "2026-01-31T14:03:20Z" } },
    { "name": "mac-desktop", "holder": null },
    { "name": "sim-slot-1", "holder": null },
    { "name": "sim-slot-2", "holder": null }
  ],
  "jobs": [
    {
      "job_id": "20260131-140309-a1b2c3", "state": "building", "message": "Building",
      "workspace_id": "1a2b3c4d5e6f7a8b", "action": "test", "platform": "macos", "kind": "unit",
      "client": "agent", "submitted_at": "2026-01-31T14:03:09Z"
    }
  ],
  "disk_free_bytes": 999787929600,
  "xcode_version": "Xcode 27.2",
  "wifi": { "rssi_dbm": -25, "noise_dbm": -95, "transmit_rate_mbps": 2401.0 }
}
```

- `resources`: always these four, in this order. `holder` is `null` when free, or when the holder file is unreadable.
- `jobs`: non-terminal jobs, oldest first (the queue). `kind` only for test jobs.
- `disk_free_bytes` (integer): space available on the volume of the root.
- `xcode_version` (string or `null`): first line of `/usr/bin/xcodebuild -version`; `null` if it fails.
- `wifi` (object or `null`): signal of the Mac's Wi-Fi interface from CoreWLAN, in dBm and Mbit/s; `null` when there is no Wi-Fi interface or it is not associated.

### `run-job <id>` (internal)

Started by submit only; refused by dispatch. Runs the job and exits with its exit code.

## Job states and outcomes

| State | Terminal | When |
| --- | --- | --- |
| `queued` | no | Created by submit; the runner has not started |
| `waiting_for_lock` | no | The runner waits for the workspace lock or a global resource |
| `building` | no | `xcodebuild build` / `build-for-testing` or the `swift test` build/run is in progress |
| `testing` | no | The test phase (after `build-for-testing`) is running |
| `finished` | yes | The runner completed; outcome says how |
| `failed` | yes | `mac-run` or the runner failed: outcome `error`, e.g. the runner could not be started or died |
| `cancelled` | yes | Cancelled; outcome `cancelled` |

| Outcome | Exit code | When |
| --- | --- | --- |
| `passed` | 0 | Build or tests succeeded |
| `tests_failed` | 1 | Tests ran and at least one failed |
| `build_failed` | 2 | The build failed |
| `lock_timeout` | 3 | A lock was not acquired within `lock_wait_seconds` |
| `cancelled` | 5 | Cancelled |
| `error` | 70 | Anything else went wrong |

`exit_code` in JSON is the number in this table. `--follow` exits with it too.

## On-disk layout

```
<root>/
  jobs/<job-id>/
    request.json  status.json  log.txt  result.json
    runner.pid  runner.lock  cancel-requested
  workspaces/<workspace-id>/
    src/  DerivedData/  results/<job-id>/  meta.json  .job.lock
  locks/
    build.lock  mac-desktop.lock  sim-slot-1.lock  sim-slot-2.lock
  packages/
    xcode/  swiftpm/
  drain          (reserved)
```

All files are written atomically as JSON with sorted keys and ISO 8601 dates. Clients should read through `mac-run`, not these files.

- `request.json`, `status.json`, `log.txt` are created by submit; `result.json` when the job ends (by the runner, or by `cancel` when no runner is left); `runner.pid` (the runner's process id) by submit; `runner.lock` is held (flock) by the live runner; `cancel-requested` is an empty marker.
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
  "only": ["AppTests/Login"], "include_performance": false, "client": "agent",
  "lock_wait_seconds": 1200, "submitted_at": "2026-01-31T14:03:09Z"
}
```

`kind`, `subdir`, `workspace_file`, `project`, `scheme`, `device` are omitted when not given. `only` is always an array.

### status.json

```json
{ "state": "finished", "message": "Tests failed", "updated_at": "2026-01-31T14:09:00Z", "outcome": "tests_failed", "exit_code": 1 }
```

`outcome` and `exit_code` only when terminal.

### result.json

```json
{ "outcome": "tests_failed", "exit_code": 1, "results_directory": "/Volumes/Build/mac-test/workspaces/1a2b3c4d5e6f7a8b/results/20260131-140309-a1b2c3", "finished_at": "2026-01-31T14:09:00Z" }
```

### meta.json

```json
{
  "source_path": "/home/agent/app", "branch": "main",
  "created_at": "2026-01-30T09:00:00Z", "last_used_at": "2026-01-31T14:03:09Z",
  "last_result": { "job_id": "...", "action": "test", "platform": "macos", "kind": "unit", "outcome": "passed", "finished_at": "2026-01-31T09:10:00Z" }
}
```

`branch`, `last_result` and `last_result.kind` are omitted when absent.

### Results directory

`<workspace>/results/<job-id>/` contains `summary.json`, `build.xcresult`, `test.xcresult`, `attachments/`, and for package tests xunit XML files.

`summary.json`:

```json
{
  "counts": { "total": 10, "passed": 8, "failed": 1, "skipped": 1, "expected_failures": 0 },
  "failures": [ { "test": "Class/testName()", "target": "AppTests", "message": "...", "file": "File.swift", "line": 12 } ],
  "build_errors": [ { "message": "...", "file": "File.swift", "line": 3 } ],
  "log_excerpt": [ "line", "line" ],
  "failure_screenshots": [ "attachments/shot.png" ]
}
```

- `counts` is omitted when no tests ran (build jobs, or a test job that failed before testing).
- In `failures`, `target`, `file`, `line` are optional; in `build_errors`, `file` and `line` are optional.
- `failure_screenshots` are paths relative to the results directory. For UI tests these are usually screen recordings (`.mp4`), since Xcode records the screen during UI tests; images (`.png`, `.jpg`, `.heic`) appear when a test attaches them.

## Resources and locking

Locks are flock files under `locks/` (the kernel drops them when a process dies). The global resources are `build`, `mac-desktop`, `sim-slot-1`, `sim-slot-2`.

- A job holds its workspace lock (`workspaces/<id>/.job.lock`) for its whole run, so two jobs never run in one workspace at once.
- The build phase holds `build` (for `build`, `build-for-testing` and `swift test`).
- For the test phase the job releases `build` and takes `mac-desktop` (every macOS `xcodebuild` test kind) or a free `sim-slot` (iOS simulator).
- A job never holds two global resources at once.
- A job that cannot get a lock waits up to `lock_wait_seconds`, setting its message to `Waiting for <lock>: <client> job <id> since HH:MM…` (naming the current holder), then ends with outcome `lock_timeout`.
- Performance tests (test names containing `Performance`) are skipped unless `--include-performance` is given.
- UI and `all` test kinds run serially (no parallel testing); unit tests may run in parallel.
- xcodebuild runs with signing overridden: macOS ad-hoc (`CODE_SIGN_IDENTITY=-`, manual style, empty team and provisioning profile), iOS simulator `CODE_SIGNING_ALLOWED=NO`.

## Reserved

- A drain flag file `<root>/drain` will make `submit` refuse new jobs (for maintenance). Not implemented; the check belongs in `submit`.
- Exit code 4 belongs to the client ("Mac unreachable").
