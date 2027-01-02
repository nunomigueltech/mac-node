# mac-node

mac-node lets agents on a Linux VM build, test and drive native macOS and iOS apps on a Mac mini on the home LAN. The Mac side, `mac-run`, owns every rule: the locks, the job queue, the workspace layout, the simulators and the UI sessions. The MCP server (`mac-node-mcp`), the `mac-test` command line and the GitHub runner on the Mac are all clients of it, so agents and CI share one queue. Jobs run on the Mac independently of SSH, so a Wi-Fi drop never kills one; clients start a job, poll it and fetch its results.

```
VM (paseo)                                      Mac mini (builder)
 agents ─MCP→ mac-node-mcp (TS, stdio) ─SSH:22→ mac-node-dispatch (key forced command)
              mac-test CLI (same core)              └→ mac-run (owns locks, jobs, xcodebuild,
                                                        simulators, UI sessions) ← GitHub runner
```

## Repository layout

- `Sources/MacRunCore`, `Sources/mac-run`: the `mac-run` command (queue, jobs, workspaces, sessions, simulators, cleanup, doctor).
- `Sources/DispatchCore`, `Sources/mac-node-dispatch`: the SSH forced command and its allowlist.
- `Sources/UICore`, `Sources/macui`: the macOS UI helper, which acts only on the app under test.
- `Sources/LiveCopyCore`: what starts a hidden copy and talks to it, shared by `mac-run` and the test layer.
- `HiddenUILayer/`: the layer that `hidden-ui` jobs compile a client's UI tests against; installed beside `mac-run` as sources.
- `Tests`: Swift unit tests.
- `vm/`: the TypeScript VM side (`vm/src/mcp` the MCP server, `vm/src/cli` the `mac-test` command, `vm/src/core` what they share).
- `fixtures/`: a tiny multiplatform app and package used to test the service.
- `install/`: `mac.sh`, `vm.sh` and the systemd units (`install/systemd`); `common.sh` holds what both installers share.
- `scripts/`: `configure-rrsync.sh`, `fetch-axe.sh` (pinned AXe download), `sign-macui.sh` (the optional Developer ID signature of `macui`) and the development dispatch scripts.
- `.github/workflows/mac-app.yml`: the reusable GitHub Actions workflow for client repos. `ci/`: the caller template for them.
- `agent-skill/`: the skill text agents load.
- `docs/`: the contracts of `mac-run`, `macui` and the XCTest driver.
- `Makefile`: `make dist` builds what the installers install, into `dist/`.

## How it runs

There is no long-running mac-node daemon on either machine. Every process below starts when something asks for it and ends when its work is done. The VM side keeps no state of its own besides the downloaded results; the Mac side keeps all state in files and kernel locks.

### Processes

| Process | Machine | Started by | Lives |
|---|---|---|---|
| `mac-node-mcp` | VM | the agent's client (Claude Code or Codex), over stdio | until the client closes it |
| `mac-test` | VM | a person, a script, or a systemd timer | one command |
| `ssh mac-builder ...` | VM | `mac-node-mcp` or `mac-test`, once per call | one call |
| `ssh -F ... mac-node-local ...` | Mac | the CI workflow steps, once per call | one call |
| `mac-node-dispatch` | Mac | `sshd`, as the forced command of the key (the VM's and the runner's) | one call |
| `mac-run <subcommand>` or `rrsync` | Mac | `mac-node-dispatch`, from its allowlist, never through a shell | one call |
| `mac-run run-job <id>` (job runner) | Mac | `mac-run submit` | until the job is finished, failed or cancelled |
| `mac-run run-session <id>` (session keeper) | Mac | `mac-run session-start` | until the session ends |
| `xcodebuild`, `swift test`, `macui`, AXe, `simctl` | Mac | the runner or the keeper | one step of a job or one UI action |

Job runners and session keepers are started from the SSH session as their own session leaders, not by launchd (macOS privacy protection blocks launchd agents from `/Volumes/Build`). They keep running when the SSH connection ends. The GitHub runner on the Mac is another client of `mac-run`, so CI and agents share one queue; it reaches `mac-run` over SSH to localhost through `mac-node-dispatch`, for the reason given under [CI](#ci).

### One `mac_test` call

1. The agent calls `mac_test` with `path`, `kind` and `platform`. `mac-node-mcp` checks that `path` resolves under `~/.paseo/worktrees`, `~/dev` or `~/projects` and takes the git repository containing it as the source root.
2. It runs `mac-run workspace-init --source-path <git root>` over SSH. The Mac derives the workspace id from that path (16 hex digits of its SHA-256) and returns `<id>/src/`, creating `workspaces/<id>/` if needed.
3. It runs `mac-run status` and stops with `workspace_busy` if a job of that workspace is still queued or running.
4. It runs `rsync -a --delete` into `<id>/src/`, skipping `.git`, secrets and build output (see Security notes). `rrsync` accepts only paths under the workspaces folder.
5. It runs `mac-run submit --workspace <id> --action test ...`. The Mac creates `jobs/<job-id>/` (`request.json`, `status.json`, `log.txt`), starts `mac-run run-job <job-id>` detached and answers at once. `mac_test` returns the `job_id` with state `queued`.
6. The runner takes the workspace lock (with `clean`, it then moves the workspace's `DerivedData` to the trash), then the `build` lock, and runs `xcodebuild build-for-testing`. It releases `build` and takes `mac-desktop` (macOS) or a free `sim-slot` (iOS). On macOS UI runs it first copies the test products to a stage on the Mac's internal disk and runs them from there, because a runner built on the external volume hangs on a privacy prompt. It then runs the tests with `test-without-building`; on macOS UI runs it first stops any app left running from the stage (leftovers of earlier runs and sessions), fails the job if a system dialog is on screen (it never clicks it) and hides the other apps on the desktop (it never quits those). After the tests it stops the app they left running and adds a `warnings` line to the summary for each app that has more windows open than before (`Windows left open by the tests: Finder +2`); it never closes them. Tests that fail only with `Failed to look up screen` (the display changed during the run) are run once more ([Screen lookup re-run](docs/mac-run.md#screen-lookup-re-run)). macOS test builds omit debug symbols so a failing test does not make the runner read the external volume. Builds, package test runs and macOS tests write their temporary files to a mac-node folder that is emptied before and after each job. macOS UI jobs and sessions also delete day-old files of sandboxed test processes as they end ([Temporary files](docs/mac-run.md#temporary-files)). On iOS it first checks out a throwaway copy of a golden simulator, and it deletes the copy before releasing the slot. Progress goes to `status.json` and `log.txt`.
7. The agent calls `mac_wait`, and again while the result has `next`. `mac_wait` polls `mac-run job <job-id> --wait-seconds N`. `mac_job` instead waits up to 40 seconds for a change and returns the new log lines only when `include_log` is true.
8. The runner writes the summary and attachments to `workspaces/<id>/results/<job-id>/`, then `result.json` and a terminal state.
9. `mac_wait` returns the results of the finished job; `mac_results` does the same later. Both run `mac-run results <job-id>`, then rsync the results folder (without `*.xcresult`) to `~/screenshots/mac-test/<workspace-id>/<job-id>/` on the VM and return the summary, the failures and the local paths of the screenshots.

`mac-test test` (with `--kind`, `--platform`, optional `--scheme`, `--device`, `--only`, `--test-timeout <seconds>`, `--clean`) does the same steps in one process: it starts the job, polls it until it ends, downloads the results and exits with the job's exit code. Ctrl-C cancels the job (`mac-run cancel`) and exits 130.

### When the connection drops

- A job never depends on SSH. The runner keeps going and `status.json` keeps changing.
- An SSH failure (exit 255), a timeout or an rsync connection error counts as "Mac unreachable". The client retries the call after 2, 4, 8 and 16 seconds, then every 30 seconds, until the call's own time budget is spent.
- `mac_job` then returns the state `unreachable_retrying`. This state is made up by `mac-node-mcp`, not by the Mac. The job keeps running, so the agent calls `mac_job` again later. `mac_status` answers `reachable: false` instead of failing. `mac_wait` retries inside the call, then returns the ids still open in `next`: one that never answered during the call is `unreachable_retrying`; one that answered keeps its last state, with a message that the Mac is unreachable.
- `mac-test test` and `mac-test wait` print `Mac unreachable since <time>` and keep retrying. After 10 minutes they exit with 4 and leave the job running. Check it with `mac-test status`. `wait --timeout` also exits 4 when the Mac is unreachable as its time runs out.
- `submit` is not retried, because a timed-out call may still have queued a job. Starting again then reports `workspace_busy` with that job's id.
- `ui` calls that change the app are not retried. Screenshots, `ui_tree` and logs are.
- A UI session keeper is detached in the same way, so a dropped connection does not end the session. The idle limit still applies.

### When a resource is busy

- The resources are `mac-desktop` (1), `sim-slot` (2: `sim-slot-1` and `sim-slot-2`), `build` (1), `package-slot` (2: `package-slot-1` and `package-slot-2`) and the [hidden copy slots](docs/mac-run.md#hidden-copy-slots): `live-slot` (4), `uitest-slot` (4) and `shared-slot` (4), which live sessions and UI tests both take. They are kernel `flock` locks, which the kernel drops when their holder dies, so a crash leaves nothing stale. A job also holds its workspace lock, so two jobs never run in one workspace.
- A job never holds two of them at once. A package test job compiles under `build` and runs its tests under a `package-slot`, so other jobs can build meanwhile. A UI session holds `mac-desktop`, one `sim-slot` or one hidden copy slot for its whole life, so a job and a desktop session exclude each other.
- A `hidden-ui` job runs UI tests in hidden copies of the app, off the desktop. Up to 8 run at once and jobs share the copy slots by demand ([Hidden UI tests](docs/mac-run.md#hidden-ui-tests)).
- A job that cannot get a lock stays in the state `waiting_for_lock`, with a message such as `Waiting for mac-desktop: 2nd in line, behind ci job <id>; held by agent job <id> since 14:02`, and polls for the lock. Waiting jobs take a lock in order of submission time, where a CI job counts as submitted 15 minutes earlier. A waiter whose turn has not come leaves a free lock alone, and a waiter that crashed, timed out or was cancelled leaves the line at once.
- The wait limit is counted from submission (`--lock-wait-seconds`, default 3600). After that the job ends with outcome `lock_timeout`, and `mac-test` exits with 3. Retry later or do other work.
- A UI session waits for its resource in the same line as the jobs (in the same order), in the state `waiting`, with a message naming its place. The session keeps its place while a client polls it (`mac_wait` does that, and so does any `ui` or `session` call), and gives it up with `start_failed` after 120 s without a poll or 3600 s in total. The idle and 20-minute limits start when it gets the resource.
- While the Mac is draining (`mac-test drain`), `submit` and `session-start` exit 75. Jobs and sessions that already exist keep running.
- Job outcomes and `mac-test` exit codes: `passed` 0, `tests_failed` 1, `build_failed` 2, `lock_timeout` 3, `cancelled` 5, `error` 70. Exit 4 is the client's own "Mac unreachable", and 6 its "job still running" (`mac-test wait --timeout`).
- A test process that holds more than 4 GB of memory is stopped and its job ends `tests_failed`; `reap` stops test processes that a killed job left behind ([Memory limit](docs/mac-run.md#memory-limit)). UI jobs and macOS sessions fail at once while macOS's out-of-memory window is open, until the owner closes it.

### A UI session

1. The app must first be built by a passing `mac_build` or `mac_test` job for the same platform.
2. `ui_session_start` runs `mac-run session-start --target mac|ios|live --app-job <job-id>` (`live` first for Carrel Writer; the MCP tool's `desktop` is `mac` here). The Mac creates `sessions/<session-id>/`, starts `mac-run run-session <session-id>` detached and answers with state `starting`. `mac-node-mcp` polls `mac-run session` and returns the first screenshot once the state is `active`.
3. The keeper takes `session.lock` and then its resource, without waiting. On macOS it stops any app left running from the stage, then copies the app into the session's folder on the internal disk, `~/Library/Caches/mac-node/stage/sessions/<session-id>/` (`macui` disclaims responsibility, so it lacks sshd's Full Disk Access, and anything it touches on `/Volumes/Build` raises a removable-volume prompt and blocks), then launches the copy with `macui launch` (not while a system dialog is on screen: the start fails and names it), hides the other apps on the desktop, brings the app to the front and waits until it has a window (after every later launch too), with its home directory redirected to `home-<n>/` in that folder; the app's output, screenshots and typed text are there too. On macOS with the XCTest driver (the default) it then copies the driver into `driver/` in that folder and starts it with `xcodebuild test-without-building`; it stops the driver again before it stops the app. On iOS it first checks the pinned AXe version, then checks out a copy of a golden simulator, installs the app and launches it.
4. Each tool call (`tap`, `type_text`, `screenshot` and the others) runs `mac-run ui <action> --session <id>`. One action runs at a time per session. Each call counts as activity and returns a screenshot. On macOS the action goes through the session's driver: the XCTest driver by default (a UI test that the keeper runs for the length of the session; it needs no privacy grant) or `macui` (`--driver macui`, the fallback that needs its Accessibility and Screen Recording grants). Both refuse anything but the app under test's windows (exit 77). On iOS it goes through AXe and `simctl`, aimed at the session's own simulator copy.
5. The session ends when the agent calls `ui_session_end`, after 2 minutes without activity (`idle`), or 20 minutes after it became active (`time_limit`). The keeper checks every second. It then stops the app, deletes the session's internal folder and the simulator copy (iOS), releases the lock and writes `ended` with its `end_reason`.
6. If the keeper dies, readers report the session as `ended` with `keeper_died`, and `reap` records it, stops the macOS app and deletes the session's internal folder.

A live session (`target` `live`, Carrel Writer and its trial builds only) drives a hidden copy of the macOS Debug app instead, without the desktop, so up to eight run at once. `libInject.dylib`, installed beside `mac-run`, is loaded into the copy. It can quit and start the app again with launch arguments (the data is kept only if the app build supports `--kept-store`, and the app's settings never are). A crash leaves the session without an app until it is started again. Its pictures, and those of `hidden-ui` tests, show the mouse cursor the app asks for, and a live session's results name it ([The cursor in pictures](docs/mac-run.md#the-cursor-in-pictures)). It drags and resizes its own window, goes full screen, switches between light and dark, answers alerts and opens and saves through stand-in panels, but it has no `app_reset`, supports fewer actions and lasts longer (15 minutes idle, 2 hours in total). With the job of a `mac_build` for `mac-catalyst`, it is a light copy of the iPhone app: the iOS code on the Mac, not an iPhone, with Apple's simulator as the final check. See [Live sessions](docs/mac-run.md#live-sessions).

### Scheduled work

Systemd timers on the VM run `mac-test reap` every 10 minutes, `mac-test gc --nightly` at 03:00 and `mac-test gc --weekly` on Sundays at 04:00. Each one runs `mac-run` on the Mac over SSH, like any other client. Nothing is scheduled on the Mac. For `gc`, the VM first lists the workspaces and tells the Mac which agent workspaces' source folders no longer exist (`--gone-workspace`). See [Scheduled cleanup](#scheduled-cleanup).

### Where state lives

- VM: the installed code in `/usr/local/lib/mac-node` and the wrappers in `/usr/local/bin`; the systemd units; the `mac-builder` alias in `~/.ssh/config`; downloaded results in `~/screenshots/mac-test/`. Poll positions of `mac_job` live in the memory of `mac-node-mcp`.
- Mac, under `/Volumes/Build/mac-test`: `jobs/<job-id>/` (status, log, result), `sessions/<session-id>/`, `workspaces/<id>/` (`src/`, `DerivedData/`, `results/`, `meta.json`), `locks/`, the `drain` marker and `gc.log`. The simulator device set (goldens and per-run copies) is in `/Volumes/Build/sims`.
- Mac, internal disk: the test stages in `~/Library/Caches/mac-node/stage/<workspace-id>/` (kept between runs, pruned by `gc` and by the next stage that needs room), and the files of each UI session that `macui` or the app touch, in `~/Library/Caches/mac-node/stage/sessions/<session-id>/` (the app copy, app output, home folders, screenshot; deleted when the session ends).
- Mac, elsewhere: the installed binaries in `/usr/local/libexec/mac-node` and the dispatch log in `~/Library/Logs/mac-node/dispatch.log`.

The full layout is in [`docs/mac-run.md`](docs/mac-run.md) (On-disk layout).

## Install

The owner runs every step. The installers are idempotent. Each is run from a clone that only the installing user can write: they refuse a clone, a `dist/` folder or a parent folder that another user (or group, or everyone) could change.

### Where things land

- Mac: real files in `/usr/local/libexec/mac-node/` (`mac-run`, `mac-node-dispatch`, `macui`, `libInject.dylib`, `libInject-catalyst.dylib`, `rrsync`, `AXe/`, `xcdriver/`), root-owned, with symlinks in `/usr/local/bin`. This differs from "binaries in `/usr/local/bin`" because `mac-run` finds `macui`, `rrsync`, the `AXe/` folder and the `xcdriver/` folder (the XCTest session driver) beside its real executable.
- VM: the code in `/usr/local/lib/mac-node`, root-owned, with small wrappers `mac-node-mcp` and `mac-test` in `/usr/local/bin`.

### On the Mac, as the admin user

```bash
git clone <this repository> mac-node && cd mac-node
umask 022
make dist
sudo install/mac.sh
```

`make dist` builds the three Swift programs and the harness of live sessions (`libInject.dylib`, and `libInject-catalyst.dylib` for Mac Catalyst copies), copies the sources of the hidden UI test layer into `dist/mac/hidden-ui`, configures `rrsync` to use Homebrew's rsync, builds the XCTest session driver into `dist/mac/xcdriver` (`scripts/build-xcdriver.sh`; its runner is ad-hoc signed and needs no privacy grant) and fetches the pinned AXe. `sudo install/mac.sh` copies them into `/usr/local/libexec/mac-node`, links them in `/usr/local/bin` and creates the missing folders under `/Volumes/Build`.

Optionally, to keep `macui`'s grants across upgrades, sign it with your Developer ID: `security find-identity -v -p codesigning` lists the names, then `make dist SIGN_IDENTITY="Developer ID Application: Name (TEAMID)"` signs `macui` (identifier `com.mac-node.macui`, with a secure timestamp, so the Mac needs to reach Apple's timestamp server). If the keychain is locked (it is over SSH), run `security unlock-keychain` in that shell first. `make dist` fails rather than fall back to an ad-hoc signature when signing fails, and `sudo install/mac.sh` prints the signature it installed. `mac-run` and `mac-node-dispatch` stay ad-hoc signed because no grant depends on them. This is untested on this Mac until the owner's install: the certificate is in the admin's keychain, not builder's.

Then, in this order:

1. **Approve `macui` (optional: only if you use `driver: macui` sessions).** The default XCTest driver needs no grant, and `doctor` only warns while `macui` has none. Over Screen Sharing, as builder at the console, run `mac-test doctor --interactive` (or `/usr/local/bin/mac-run doctor --interactive` on the Mac itself) and allow Accessibility and Screen Recording for `/usr/local/libexec/mac-node/macui` in the dialogs. `macui` is ad-hoc signed, so macOS ties its grants to the exact build and every install voids them. After every install, in System Settings › Privacy & Security, under Accessibility and under Screen Recording, remove the old `macui` entry first (a stale entry for the same path silently does nothing), then add `/usr/local/libexec/mac-node/macui` again. `sudo install/mac.sh` ends with this step under `After this install:`, and `mac-test doctor` and a macOS `ui_session_start` name it when a grant is missing. macOS also shows a screen-capture alert for `macui` ("requesting to bypass the system private window picker", naming `com.apple.sshd-session` because `macui` is not an app bundle) at its first capture, and about monthly after that: answer Allow at the Mac, because while it is unanswered `mac-run` refuses to start macOS UI runs and sessions. The answer is kept per executable path, so the installed `macui` gets its own first alert, and `doctor` reports it (see [docs/macui.md](docs/macui.md)). With a Developer ID signature (above) the grants are given once and survive upgrades while the same identity and identifier are used. `doctor` reports which kind is installed.
2. **Golden simulators.** Move builder's simulator device set to `/Volumes/Build/sims/Devices` as described in `docs/mac-run.md` (Simulator pool, Where devices live). Then, as builder at the console: `/usr/local/bin/mac-run sims-setup`.
3. **Restrict the key.** `sudo install/mac.sh authorize-key` first checks that `mac-node-dispatch` answers `mac-run status` as builder. It then adds `command="/usr/local/bin/mac-node-dispatch",` in front of the single line of builder's key file that has `from="192.168.1.172"`. The key file is the one sshd reads for builder (`sshd -T -C user=builder,host=<client address>,addr=<client address>`, so a `Match User builder` setting counts; `Match` blocks on `LocalAddress`, `LocalPort` or `RDomain` are not evaluated). If sshd's list stays inside builder's home and includes `~builder/.ssh/authorized_keys` (the default), the command edits that file as builder and prints the rollback `sudo -u builder /bin/cp -p <backup> <key file>`. If it is a single absolute path outside builder's home, as in the hardening under Security notes, that file must exist, be readable by others and be owned by root, with every folder above it (as named and as resolved) root-owned and not writable by others and no link on the path other than macOS's own `/etc`, `/var` and `/tmp` (links to `/private/…`; name the file by its real path otherwise), and sshd must have no `AuthorizedKeysCommand`; the command then edits it as root, keeping its owner and mode, and prints the rollback `sudo /bin/cp <backup> <key file>`. Either way the backup, made before the edit, is `<key file>.mac-node-backup-<timestamp>`, and any other setting stops the command with a message. It warns when the line has no `restrict` option. Running it again does nothing.

4. **CI runner key (only for CI).** `sudo install/mac.sh authorize-runner` creates the runner's key and the ssh alias `mac-node-local` for it, and checks that it reaches `mac-run` and nothing else; see [CI](#ci).

### On the VM, as `rhif`

```bash
git clone <this repository> mac-node && cd mac-node
umask 022
make dist
sudo install/vm.sh
```

This installs the wrappers, the five systemd units (the three timers are enabled and started), the `mac-node` MCP server for Claude Code (user `paseo`, user scope) and a `[mcp_servers.mac-node]` table in paseo's `~/.codex/config.toml`.

Do not use `/etc/claude-code/managed-mcp.json`. It takes exclusive control of MCP servers, turns off Playwright and makes Claude Code exit when launched with `--mcp-config`. `doctor` fails if the file exists.

Finally, as `paseo` on the VM: `mac-test doctor`.

## Using it

### MCP tools

| Tool | What it does |
|---|---|
| `mac_status` | Is the Mac reachable, who holds each resource, queue, free disk, internal disk and test stages, Xcode version, Wi-Fi, memory pressure |
| `mac_build` | `path`, `platform` (`macos`, `ios-sim`, `mac-catalyst`: the app's iOS code built for a live session), optional `scheme`, `device`, `clean` (see [Cleaning the build folder](docs/mac-run.md#cleaning-the-build-folder)). Syncs, queues a build, returns `job_id` |
| `mac_test` | As `mac_build`, plus `kind` (`package`, `unit`, `ui`, `hidden-ui`, `all`) and optional `only` and `test_timeout_seconds` (1 to 600, default 300: the time limit of each UI test; `ui`, `hidden-ui` and `all` only). `hidden-ui` is macOS and Carrel Writer only |
| `mac_wait` | `ids` (1 to 4 job or session ids): waits until one job ends or one session is active or ended, at most 240 s (40 s for a client other than Claude Code and Codex), then up to 25 s (12 s) to fetch results. A finished job carries what `mac_results` returns; `next` lists the ids still open |
| `mac_job` | `job_id`, `wait_seconds` (0 to 60), `include_log` (default false): state, message, outcome and timestamps; the new log lines only with `include_log` |
| `mac_results` | Summary, failures with file and line, failure screenshots, warnings (such as windows a UI test left open, or tests re-run after the display changed) |
| `mac_cancel` | Stops a job |
| `mac_gc` | The regular cleanup; `dry_run` defaults to true |
| `ui_session_start`, `ui_session_end` | Start and end an interactive session. `target` `live`, first choice for Carrel Writer, is a live app: a hidden copy off the desktop (15 minutes idle, 2 hours at most); it alone takes `keyboard_navigation`, macOS's "Keyboard navigation" for that copy. `desktop` (alias `mac`) takes the Mac desktop and `ios` an iOS simulator (2 minutes idle, 20 minutes at most) |
| `app_launch`, `app_terminate`, `app_reset` | Control the app in the session |
| `screenshot`, `ui_tree`, `logs` | Look at the app (in a live app `ui_tree` marks the element with the keyboard focus) |
| `tap`, `click`, `type_text`, `press_key`, `scroll`, `swipe`, `wait_for` | Act on the app |
| `menu_select`, `window_resize`, `drag` | macOS only (`drag` needs the default XCTest driver or a live app) |
| `open_url`, `set_location`, `push_notification`, `grant_permission`, `device` | iOS only |
| `set_appearance` | iOS and live apps (in a desktop session a macOS app follows builder's shared system appearance, which mac-node does not change) |

Only paths under `~/.paseo/worktrees`, `~/dev` and `~/projects` are synced. The skill text in `agent-skill/mac-node/SKILL.md` tells agents how to use the tools, including what to do when a failure is a step for the owner at the Mac (see "A step for the owner at the Mac is not a failure").

### `mac-test`

```
mac-test status
mac-test wait <job-id> [--timeout SECONDS]
mac-test wait-session <session-id> [--timeout SECONDS]
mac-test build <path> --platform macos|ios-sim|mac-catalyst [--scheme S] [--device D] [--clean]
mac-test test <path> --kind package|unit|ui|hidden-ui|all --platform macos|ios-sim [--scheme S] [--device D] [--only X]... [--test-timeout SECONDS] [--clean]
mac-test gc [--dry-run] [--nightly | --weekly]
mac-test drain [--resume]
mac-test reap
mac-test doctor [--interactive]
```

Exit codes: 0 passed, 1 tests failed, 2 build failed, 3 Mac busy past the wait limit (jobs wait up to 60 minutes for a lock), 4 Mac unreachable, 5 cancelled, 6 job still running (`wait --timeout`), 64 usage error, 65 invalid input, 70 error, 130 interrupted. For `doctor`: 0 when no check fails, 1 when one fails, 4 when the Mac is unreachable. Results are copied to `~/screenshots/mac-test/<workspace-id>/<job-id>/`.

`wait <job-id>` follows a job that `mac_build` or `mac_test` started until it ends, then prints the results exactly like `test` and exits with the codes above. Unlike `test`, an interrupt (exit 130) does not cancel the job, because `wait` did not start it. `--timeout SECONDS` (1 to 7200, no limit by default) stops following after that time without cancelling the job: it prints the job's state and the command to run again and exits 6, or 4 when the Mac is unreachable then. Like `wait-session`, it reaches the Mac through the connection the MCP tools opened, so start it right after `mac_build` or `mac_test`.

`wait-session <session-id>` is for a session that waits in line (`ui_session_start` returned `waiting`). It asks about the session at least every 30 s, which keeps its place, prints the place when it changes, and exits 0 when the session is active, 70 when it ended (printing the reason), 3 when still not active after `--timeout` (default 3600 s, at most 7200), 4 when the Mac was unreachable at the last check and 130 when interrupted. `wait-session` reaches the Mac through the SSH connection that the MCP tools opened (an agent's sandbox cannot open its own): when it exits 4, call `mac_status` once and start it again; do not loop.

Agents wait with `mac_wait`, which works from their sandbox. `wait` and `wait-session` are for use outside it.

### CI

The CI job for a client repo is a reusable workflow, `.github/workflows/mac-app.yml` in this repository. A client repo holds only a short caller, copied from `ci/mac-app.yml` to `.github/workflows/mac.yml`: it owns the triggers, the `paths` lists, the concurrency group, the draft check and the inputs. The reusable workflow owns the job: the runner label, the matrix, the checkout, the helper script and the steps. Its steps queue their jobs in the same `mac-run` queue as the agents. The `github` context in the reusable workflow is the caller's, so its event conditions follow the caller's triggers.

The inputs are `project-subdir` (the folder with the Xcode project or workspace), `scheme`, `package-subdir` (the Swift package folder; empty skips the package tests), `workspace-file`, `ui-tests`, `macos-ui-kind` and `platform`. `scheme` is required; the other six are optional and default to empty. `ui-tests` chooses which UI tests run, `macos-ui-kind` and `platform` where they run (see below). The reusable workflow is public API: an input is renamed or removed only in a new major version.

A client repo must belong to the same GitHub account as mac-node: a reusable workflow uses the caller's self-hosted runners only then.

**Versions.** A caller pins `uses:` to the full commit SHA of a mac-node release, with the tag in a comment: `uses: nunomigueltech/mac-node/.github/workflows/mac-app.yml@<sha> # v1.0.0`. mac-node is tagged `vX.Y.Z` after merges to `main`, the first tag following the PR that added this workflow; there is no moving major tag such as `v1`. To bump, take the SHA of the new tag from the mac-node repository itself: only a tag on `main` counts, and never a SHA from a fork.

**Never attach a self-hosted runner to the public mac-node repository.** The Mac's runners serve the private client repos only, and a runner on a public repository would run code from anyone's pull request on the Mac.

What runs on which event, on each platform leg: the UI tests run on push to main, on ready pull requests and on manual dispatch; the package tests (macOS leg only, and only when `package-subdir` is set) run on push to main, on ready pull requests, on the nightly schedule and on manual dispatch; the plain build runs only on the nightly schedule, as the clean build, because the UI test step already builds the app with `build-for-testing`. Draft pull requests run nothing. Pull requests run the Mac CI only when their base branch is `main`: a pull request stacked on another branch runs nothing, so a stack does not test the same code at every level.

The optional `ui-tests` input changes which UI tests run:

- Empty (the default): as described above. The nightly schedule builds only; every other event runs the full UI suite.
- `all`: the full UI suite on every event, also on the schedule, where no plain build then runs.
- Anything else: a comma-separated list of selectors (`Target`, `Target/Class` or `Target/Class/method`; whitespace around entries ignored). Every event, also the schedule, runs the UI tests with one `--only` per entry on each platform leg that runs, and no plain build runs on the schedule. With `ui`, a selector that matches no test is skipped, so one list can serve both legs. With `hidden-ui` it ends the macOS leg with an error and no test runs, so a mistyped name cannot pass with fewer tests.

The optional `macos-ui-kind` input says how the macOS UI tests run. The iOS leg always runs `ui`, on the simulator.

- Empty or `ui` (the default): on the Mac's real desktop. The test phase holds the desktop (`mac-desktop`), so these runs wait for each other and for desktop sessions.
- `hidden-ui`: in hidden copies of the app, without the desktop. Only for `com.carrelwriter`; another app ends the job with `error`. Not every check works in a copy, and `ui` stays the run on the real app ([Hidden UI tests](docs/mac-run.md#hidden-ui-tests)). When tests fail, the log has one `FAILED <target>/<test>: <message>` line for each failure after the results JSON.

The optional `platform` input runs one leg: `macos` or `ios-sim`. Empty runs both. Any other value of `platform` or `macos-ui-kind` fails the job before anything runs on the Mac.

When the two platforms need different lists, call the workflow twice, each call with its own `platform` and `ui-tests`: for example `platform: macos`, `macos-ui-kind: hidden-ui`, `ui-tests: all` and `platform: ios-sim` with the iOS selectors. For a desktop run alone, set `platform: macos` and leave `macos-ui-kind` empty; leave `package-subdir` empty too to skip the package tests.

A stacked pull request is retargeted to `main` by GitHub when the parent merges and its branch is deleted. The retarget alone starts no run. After the parent merges, the agent rebases the child onto `main` and pushes, and that push starts the run, which tests the real merge with `main`: a stacked pull request runs at its first push after it is retargeted to main.

Set the caller's `workspace-file` input (a path relative to the repository root) when the project has a `.xcworkspace` with a local package, so that `mac-run` builds the workspace and not the bare `.xcodeproj`; the build and UI test steps pass it as `--workspace-file`, and it stays empty by default.

The runners must live on the internal disk, in `/Users/builder/actions-runner` and `/Users/builder/actions-runner-2` (further instances: `-3` and so on), not in `/Volumes/Build`. Each is a launchd agent, and macOS privacy protection stops launchd processes from touching the removable volume `/Volumes/Build` while nobody can answer the prompt, so a step that ran `mac-run` or rsync into the volume as a child of the runner would be blocked. Processes started by `sshd` have the access, which is why agents' calls work. So every step reaches the Mac the way the VM does: `ssh mac-node-local mac-run <subcommand> ...`, and rsync over the same alias into the workspace's `src/` with the same options and skip list as the VM client. `mac-node-dispatch` applies its allowlist to these calls, and the runner's key can do nothing else.

`sudo install/mac.sh authorize-runner` sets this up once per Mac, not per runner: every runner runs as builder, so all of them share the key and the alias. It does:

- It creates the key `~/.ssh/mac_node_runner` (ed25519, no passphrase) if it is missing, and adds `command="/usr/local/bin/mac-node-dispatch",from="127.0.0.1,::1",restrict <public key>` to the key file sshd reads for builder (see Install, step 3), after copying that file to `<file>.mac-node-backup-<timestamp>`. When that file is root's, the line is built from the public key's type and blob only.
- It writes `~/.ssh/known_hosts_mac_node_local` from the Mac's own `/etc/ssh/ssh_host_ed25519_key.pub`, and the alias in its own file `~/.ssh/mac_node_local.config`, which the reusable workflow passes to `ssh -F`. Builder's `~/.ssh/config` is not touched.
- It checks that `ssh -F ~/.ssh/mac_node_local.config mac-node-local mac-run status` returns JSON and that `... true` is refused, and prints the rollback lines for what it changed. Running it again changes nothing. Like `authorize-key`, it refuses symlinks in `~builder/.ssh`.

#### Several runners

One runner runs one job at a time, and a step that waits for the `mac-desktop` lock holds it. The reusable workflow therefore runs the macOS and the iOS UI tests as two matrix jobs, and a second runner lets both legs start at once and lets another PR start. `mac-run` still runs one build at a time, so the test phases of the two legs overlap, not their builds. The check names read `mac / mac (macos)` and `mac / mac (ios-sim)` (caller job, then the reusable workflow's matrix job), so a client whose branch protection requires `mac` must update it. Every instance has the labels `self-hosted`, `macOS`, `ARM64` and `mac-builder`, so any of them takes any job.

Two runs cannot collide in a workspace: `workspace-init --source-path "$GITHUB_WORKSPACE"` derives the workspace id from that path, and each instance has its own `_work` folder, so each instance gets its own workspace. The first run on a new instance is therefore a cold build, and the nightly cleanup deletes the `DerivedData` of every `client: ci` workspace (see `gc` in [docs/mac-run.md](docs/mac-run.md)), so each instance builds cold once a day.

Before it copies the checkout, the reusable workflow cancels any job of its workspace that is still queued or running (`cancel` waits for it to end), because GitHub can kill a cancelled run before its job is cancelled and the next run's rsync would replace the sources that job still reads. Each runner instance has its own workspace, so such a job belongs to a run that is already dead.

The caller's `on.paths` lists cannot use expressions: set the literal `apple/**` in both lists to the folder that `project-subdir` names.

**To add an instance**, the owner runs these on the Mac. `n` is the number of the new instance (the second one is 2), and `<owner>/<repo>` is the client repository (never mac-node). Set `n` in each shell, because the blocks run in different ones. `gh` must be installed on the Mac and logged in with access to the repository's runners. The token goes from `gh` through a pipe into the environment of `config.sh` (`ACTIONS_RUNNER_INPUT_TOKEN`), so nobody copies it and it appears in no command line.

As the admin user (`rhif`). It changes nothing when the folder already exists or cannot be checked. A runner that has updated itself has `bin` and `externals` as links to folders of its own, so the block copies what those two names lead to, and not the links, which would make the new instance run the first one's program:

```
n=3
old=/Users/builder/actions-runner
new=/Users/builder/actions-runner-$n
if ! sudo -u builder -H sh -c '[ ! -e "$1" ]' sh "$new"; then echo "$new already exists, or it could not be checked; nothing was changed"; else
  sudo -u builder -H rsync -a --exclude=_work --exclude=_diag '--exclude=.runner*' '--exclude=.credentials*' --exclude=.service --exclude=svc.sh --exclude=/bin '--exclude=/bin.*' --exclude=/externals '--exclude=/externals.*' "$old/" "$new/" &&
  sudo -u builder -H rsync -a "$old/bin/" "$new/bin/" &&
  sudo -u builder -H rsync -a "$old/externals/" "$new/externals/" &&
  gh api -X POST repos/<owner>/<repo>/actions/runners/registration-token --jq .token | sudo -u builder -H sh -c 'IFS= read -r ACTIONS_RUNNER_INPUT_TOKEN && export ACTIONS_RUNNER_INPUT_TOKEN && cd "/Users/builder/actions-runner-$1" && ./config.sh --unattended --url https://github.com/<owner>/<repo> --name "$(hostname -s)-$1" --labels mac-builder' sh "$n"
fi
```

Then, in builder's Terminal over Screen Sharing (launchd's GUI domain needs builder's own session):

```
n=3
cd /Users/builder/actions-runner-$n &&
  ./svc.sh install &&
  ./svc.sh start &&
  ./svc.sh status
```

The runner then shows as idle in the repository's Settings, Actions, Runners.

If the registration fails, the first block then says that the folder already exists. In that case run only its `gh api ... | sudo ...` line again, with `n` set.

If `config.sh` says the runner is already configured, do not run `./config.sh remove` in the copy, because it acts on the configuration copied from the first runner. Instead, delete the copied `.runner*` files from the new folder and run the registration step again (its `gh api ... | sudo ...` line): `sudo -u builder -H rm -f "/Users/builder/actions-runner-${n:?set n}/.runner" "/Users/builder/actions-runner-${n:?set n}/.runner_migrated"`.

**To take an instance away**, wait until it shows as idle in Settings, Actions, Runners. First, in builder's Terminal over Screen Sharing, remove its service (this stops it first; `config.sh remove` fails with `Uninstall service first` while the service is installed):

```
n=3
cd /Users/builder/actions-runner-$n && ./svc.sh uninstall
```

Then, as the admin user. It unregisters the runner and, only when that worked, deletes its folder:

```
n=3
gh api -X POST repos/<owner>/<repo>/actions/runners/remove-token --jq .token | sudo -u builder -H sh -c 'IFS= read -r ACTIONS_RUNNER_INPUT_TOKEN && export ACTIONS_RUNNER_INPUT_TOKEN && cd "/Users/builder/actions-runner-$1" && ./config.sh remove' sh "$n" &&
  sudo -u builder -H rm -rf "/Users/builder/actions-runner-${n:?set n}"
```

Its CI workspace on `/Volumes/Build` goes by itself with the 7-day rule of `gc`.

All instances share one build at a time, two simulator slots, two package slots, the one desktop and the 20 GB stage limit, so a further instance shortens the queue but makes tests slower. Each instance takes about 600 MB on the internal disk.

The reusable workflow single-quotes every argument, because dispatch splits the command line again and refuses unquoted shell metacharacters.

## Scheduled cleanup

Three systemd timers on the VM (units in `install/systemd`) call `mac-test`, which runs `mac-run` on the Mac:

| Timer | When | Command | What it does |
|---|---|---|---|
| `mac-node-reap` | 5 minutes after boot, then every 10 minutes | `mac-test reap` | Ends UI sessions whose keeper died, stops builds left by a runner that died and removes stale simulator copies |
| `mac-node-gc-nightly` | every day at 03:00 | `mac-test gc --nightly` | The regular rules plus the wipe of the CI `DerivedData` folders |
| `mac-node-gc-weekly` | Sundays at 04:00 | `mac-test gc --weekly` | The regular rules plus the package wipe and the crash-log and Xcode-leftover reports |

The two gc timers are `Persistent=true`, so a run missed while the VM was off happens at the next start. The reap timer is not: it starts 5 minutes after boot and then runs every 10 minutes.

**This departs from the brief**, which asked for LaunchAgents on the Mac. macOS privacy protection (TCC) blocks launchd jobs from reading `/Volumes/Build`, and a Full Disk Access grant for `mac-run` would lapse at every reinstall. Processes started from an SSH session are not blocked, so the VM triggers the cleanup. It also lets the VM tell the Mac which workspaces' worktrees are gone, which only the VM knows.

### Alternative: LaunchAgents (untested)

The owner could run the schedules on the Mac instead:

- Put one LaunchAgent plist per schedule in builder's `~/Library/LaunchAgents`, running `/usr/local/bin/mac-run gc --nightly`, `/usr/local/bin/mac-run gc --weekly` and `/usr/local/bin/mac-run reap` at the times above.
- Grant Full Disk Access to `/usr/local/libexec/mac-node/mac-run` in System Settings. Grant it again after every reinstall.
- The Mac cannot apply the "worktree gone on the VM" rule: without `--gone-workspace` that rule never fires, and such workspaces wait for the 7-day rule.

Nothing in this repository installs or tests this route. If you use it, disable the VM timers (`sudo systemctl disable --now mac-node-gc-nightly.timer mac-node-gc-weekly.timer mac-node-reap.timer`) so two schedules do not run.

## Cleanup and doctor

- `gc` runs on the timers above: the regular rules on every run, the nightly run adds the wipe of `DerivedData` in CI workspaces (those created with `--client ci`, as the reusable workflow does), the weekly run adds the package wipe.
- Crash logs and Xcode leftovers in builder's `~/Library` are reported (size and entry count), never deleted. `/Volumes/Build/mac-test/ci` is never touched.
- `gc` also deletes the test stages of removed workspaces, stages unused for 7 days and the internal folders of ended sessions that a crash left behind.
- A workspace in use is skipped, and every deletion or skip is appended to `/Volumes/Build/mac-test/gc.log`. `mac-test gc --dry-run` (or `mac_gc` with `dry_run` true) changes nothing but `gc.log`.
- `mac-test doctor` checks the VM, then the Mac when it answers, and prints a fix for each problem. `--interactive` also makes `macui` show its Accessibility and Screen Recording dialogs, so run it only while watching the Mac's console over Screen Sharing.

The rules and the checks are listed in the `gc` and `doctor` sections of [`docs/mac-run.md`](docs/mac-run.md).

## Maintenance

Before restarting the Mac by hand: `mac-test drain` (`update-mac-node.sh` does this itself). It stops new jobs and sessions (they fail with exit 75) and prints the running jobs and active sessions; repeat it until `safe_to_restart` is true. Afterwards: `mac-test drain --resume`. `doctor` warns while the Mac is draining. From your own terminal, start `mac-test` in the form shown under [Updating](#updating).

After a macOS update, follow [A macOS upgrade](docs/private-macos-parts.md#a-macos-upgrade): hidden copies use private parts of macOS that any update can change.

### Updating

The owner updates both machines with one command from their own computer (macOS or Linux):

```bash
sh update-mac-node.sh            # shows the new commits and asks, then builds, drains, installs the Mac and the VM, runs doctor, resumes
sh update-mac-node.sh --check    # only shows what is new, and which configuration and connections are used
sh update-mac-node.sh --rollback # puts back the installs that the last update replaced
```

What is new is listed for each machine, one line for each merged pull request or direct commit that changes what that machine runs; the others are counted. Pull request numbers and titles come from the commit text and are not checked with GitHub. `--force` reinstalls both, and `--help` describes the options and the configuration. It asks for your `sudo` password on each machine (more than once on the VM). The Mac is built, drained and installed only when a file that is installed on it changed. When something fails before an install starts, the Mac accepts jobs again; after that it stays drained. Then fix the error and run `update-mac-node.sh` again (or `--rollback`): it repeats the machines of the unfinished run, also those that already show the new version, and resumes the Mac. An interrupted `--rollback` is finished by running it again, which does not swap back a machine that is already rolled back. A Mac update also resumes a drain that you had started by hand. `--rollback` covers one update back, not the systemd units or MCP registrations. `update-mac-node.sh` signs nothing: if you sign `macui` with `SIGN_IDENTITY`, update the Mac by hand.

First time:

1. Turn on Remote Login on the Mac for the admin account, and make sure you can `ssh` to your admin account on the VM and to the Mac's from your computer.
2. In each clone (`~/mac-node` on the VM and on the Mac): `umask 022 && git pull`.
3. On your computer:

   ```bash
   scp '<you>@<VM address>:mac-node/install/update-mac-node.sh' .
   mkdir -p ~/.config/mac-node
   scp '<you>@<VM address>:mac-node/install/update.conf.example' ~/.config/mac-node/update.conf
   chmod 600 ~/.config/mac-node/update.conf   # then edit it
   ```

The configuration is `~/.config/mac-node/update.conf`; [`install/update.conf.example`](install/update.conf.example) describes it. The rest of mac-node also needs `vm_host_address` in `install/mac.sh`, `expectedMacIP` and `unraidHostIP` in `Doctor.swift`, `macAddress` in `vm/src/core/maintenance.ts`, the `mac-builder` ssh alias and, for another agent account, `agent_user` in `install/vm.sh` changed when machines change.

By hand, as the admin user in each clone, Mac first: drain (on the VM; only when the Mac changes), `umask 022`, `git pull`, `make dist`, `sudo sh install/mac.sh` or `sudo sh install/vm.sh`, then doctor and resume. The `umask 022` comes first because the installers refuse a group-writable clone. `mac-test` runs as the agent account, which must not get your terminal (it could fake a password prompt there), so from your own terminal on the VM always start it like this:

```bash
sudo setsid --wait sudo -n -u paseo -H mac-test drain < /dev/null 2>&1 | cat -v
sudo setsid --wait sudo -n -u paseo -H mac-test doctor < /dev/null 2>&1 | cat -v
sudo setsid --wait sudo -n -u paseo -H mac-test drain --resume < /dev/null 2>&1 | cat -v
```

Let the drain end by itself: Ctrl-C does not reach it in this form, and it drains the Mac again while it is still waiting.

After a Mac install, only if you use `driver: macui` sessions, re-grant `macui` as in Install (remove its old Accessibility and Screen Recording entries, add `/usr/local/libexec/mac-node/macui` again, answer Allow at its first screen capture); without it those sessions end with `start_failed`, while the default XCTest driver needs nothing.

## Security notes and known risks

Enforced:

- The dispatcher allows only the `mac-run` subcommands in `DispatchPolicy`, and `rrsync` limited to the workspaces folder. It never runs the client's command through a shell and logs every request.
- The VM syncs only paths that resolve, after symlinks, under `~/.paseo/worktrees`, `~/dev` or `~/projects`, and skips `.git`, `.claude/worktrees`, `.env*`, `*.pem`, `*.p12`, `*.key`, `id_*`, `DerivedData`, `.build`, `build/` and `node_modules`.
- Deletion on the Mac goes through one routine that follows no symlinks and is confined to [the places the owner approved](docs/mac-run.md#the-confined-delete-routine). Simulator copies under `/Volumes/Build/sims` are removed only through the simulator pool (`simctl delete` of pool copies whose data lies inside the device set).
- `macui` acts only on the app under test; installed binaries are root-owned; external tools are pinned to exact versions.

Not fixed here; the owner should know:

- **builder can undo the forced command.** Unless sshd reads a root-owned key file for builder, builder owns `~/.ssh/authorized_keys` and can edit it, so a process running as builder can remove the `command=` option. The fix is a root-owned key file for builder through sshd's `AuthorizedKeysFile` (for example `/etc/ssh/authorized_keys/%u`, owned by root, set in a `Match User builder` block). `authorize-key` and `authorize-runner` follow that setting, so the hardening can be applied before or after them. It is the owner's step and is not done by the installer. `doctor` follows the same setting (`authorized-key`): it reads `AuthorizedKeysFile` from `/etc/ssh/sshd_config` and its includes and, when the file is root-owned, passes without this warning.
- **The runner's key.** The GitHub runner lives on the internal disk and reaches `mac-run` over SSH to localhost (see [CI](#ci)). Its private key `~/.ssh/mac_node_runner` has no passphrase and is readable by anything that runs as builder, and builder can also edit `authorized_keys` (the first point). The key line is limited to `127.0.0.1`, `::1` and the dispatcher. Untested on the live Mac until the owner runs `authorize-runner` and a workflow.
- **The `mac-dev` key bypasses the dispatcher while installed.** Its key gives the VM's `paseo` user a non-interactive shell as builder, not limited to `mac-node-dispatch`'s allowlist. It is limited to the VM's address with `restrict`, and the helper is temporary (see [Installing the mac-dev helper](#installing-the-mac-dev-helper)).

## Development mode

Until the forced command is installed, set `MAC_NODE_DEV_DISPATCH` on the VM to the path of a `mac-node-dispatch` binary relative to builder's home (for example `mac-node-dev/lead/.build/release/mac-node-dispatch`). The client then runs `scripts/dispatch-over-ssh.sh`, which passes the command to that binary over ssh as sshd would. `doctor` warns (`dev-mode`) while the variable is set. The root-owned helper `mac-dev` (`push`, `run`, `pull`) copies a development build to the Mac and runs commands there; it is temporary.

A debug build of `mac-run` on the Mac can start [live sessions](docs/mac-run.md#live-sessions) without an install: set `MACNODE_DEV_ROOT` to a folder under `~/mac-node-dev`, which holds its jobs, sessions, locks and stage. With it set, only live sessions and `hidden-ui` jobs can be started.

### Installing the mac-dev helper

The owner runs these steps as the admin user `rhif` with `sudo`; agents never install it. Steps that act on `paseo`'s files use `sudo -u paseo`. The helper needs its own key and ssh alias: once `authorize-key` has run, the regular key (`~/.ssh/mac_builder`, alias `mac-builder`) is forced to `mac-node-dispatch`, which refuses any other command.

1. **VM: key and alias for `paseo`.**

   ```bash
   sudo -u paseo ssh-keygen -t ed25519 -f /home/paseo/.ssh/mac_dev -C paseo-vm-mac-dev -N ''
   sudo -u paseo tee -a /home/paseo/.ssh/config <<'EOT'
   Host mac-dev-builder
     HostName <Mac address>
     User builder
     IdentityFile ~/.ssh/mac_dev
     IdentitiesOnly yes
     StrictHostKeyChecking yes
   EOT
   ```

2. **Mac: authorize the key.** on this setup `AuthorizedKeysFile` points to the root-owned `/etc/ssh/authorized_keys/%u`, so builder's keys are in `/etc/ssh/authorized_keys/builder` and a line added to `~/.ssh/authorized_keys` is ignored (the client gets `Permission denied (publickey)`). Check with `sudo sshd -T -C user=builder,host=vm,addr=<VM address> | grep -i authorizedkeysfile`. As `rhif`, append this line to that file, with the `from=` value of the existing `mac-node-dispatch` line:

   ```text
   from="<VM address as the Mac sees it>",restrict ssh-ed25519 <public key> paseo-vm-mac-dev
   ```

   `<public key>` is the content of `/home/paseo/.ssh/mac_dev.pub`. The line has no `command=`, so it gives a non-interactive shell as builder.

3. **VM: install the script.** Save the text below as `mac-dev`, then:

   ```bash
   sudo install -m 755 -o root -g root mac-dev /usr/local/bin/mac-dev
   ```

   ```sh
   #!/bin/sh
   # Temporary development access to the Mac mini for the mac-node agent.
   set -eu
   cmd="${1:-}"
   [ $# -gt 0 ] && shift

   case "$cmd" in
     run)
       exec ssh mac-dev-builder -- "$@"
       ;;
     push)
       src=$(realpath "${1:?usage: mac-dev push <dir>}")
       case "$src" in
         /home/paseo/dev/*|/home/paseo/projects/*|/home/paseo/.paseo/worktrees/*) ;;
         *) echo "mac-dev: $src is outside the allowed folders" >&2; exit 1 ;;
       esac
       exec rsync -az --delete \
         --exclude .git --exclude .claude --exclude '.env*' \
         --exclude '*.pem' --exclude '*.p12' --exclude '*.key' --exclude 'id_*' \
         --exclude DerivedData --exclude .build --exclude node_modules \
         "$src"/ "mac-dev-builder:mac-node-dev/$(basename "$src")/"
       ;;
     pull)
       mkdir -p /home/paseo/screenshots/mac-dev
       exec rsync -az mac-dev-builder:mac-node-dev/out/ /home/paseo/screenshots/mac-dev/
       ;;
     *)
       echo "usage: mac-dev run <command...> | push <dir> | pull" >&2
       exit 2
       ;;
   esac
   ```

4. **VM: run it outside the agent's sandbox.** `paseo` runs `mac-dev` directly, not with `sudo`, and its Bash sandbox must not wrap it. Add `"mac-dev *"` to `sandbox.excludedCommands` in `/home/paseo/.claude/settings.json`, which is immutable:

   ```bash
   sudo chattr -i /home/paseo/.claude/settings.json
   sudo -u paseo sh -c 'jq ".sandbox.excludedCommands += [\"mac-dev *\"]" /home/paseo/.claude/settings.json > /home/paseo/.claude/settings.json.new && mv /home/paseo/.claude/settings.json.new /home/paseo/.claude/settings.json'
   sudo chattr +i /home/paseo/.claude/settings.json
   ```

5. **Check, as `paseo`:** `mac-dev run echo ok` prints `ok`.

The exclusion `mac-dev *` matches only when `mac-dev` is the first word of the command.

`push` keeps its own skip list, separate from the VM sync's one under Security notes.

To remove the helper: delete the `paseo-vm-mac-dev` line from `/etc/ssh/authorized_keys/builder` on the Mac, run `sudo rm /usr/local/bin/mac-dev` on the VM, and remove `"mac-dev *"` from `sandbox.excludedCommands` with the same `chattr -i`, edit, `chattr +i` steps.

## Docs

- `docs/mac-run.md`: the contract of `mac-run`.
- `docs/macui.md`: the contract of `macui`.
- `docs/xcdriver.md`: the contract of the XCTest session driver.
- `agent-skill/mac-node/SKILL.md`: the skill text for agents.
- `.github/workflows/mac-app.yml`: the reusable workflow that runs a client app's CI on the Mac.
- `ci/mac-app.yml`: the caller template for client repos.
- `AGENTS.md`: the instructions for agents who change this repository.
