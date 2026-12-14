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
- `Tests`: Swift unit tests.
- `vm/`: the TypeScript VM side (`vm/src/mcp` the MCP server, `vm/src/cli` the `mac-test` command, `vm/src/core` what they share).
- `fixtures/`: a tiny multiplatform app and package used to test the service.
- `install/`: `mac.sh`, `vm.sh` and the systemd units (`install/systemd`).
- `scripts/`: `configure-rrsync.sh`, `fetch-axe.sh` (pinned AXe download) and the development dispatch scripts.
- `ci/`: the GitHub Actions workflow template for client repos.
- `agent-skill/`: the skill text agents load.
- `docs/`: the contracts of `mac-run` and `macui`.
- `Makefile`: `make dist` builds what the installers install, into `dist/`.

## Install

The owner runs every step. The installers are idempotent. Each is run from a clone that only the installing user can write: they refuse a clone, a `dist/` folder or a parent folder that another user (or group, or everyone) could change.

### Where things land

- Mac: real files in `/usr/local/libexec/mac-node/` (`mac-run`, `mac-node-dispatch`, `macui`, `rrsync`, `AXe/`), root-owned, with symlinks in `/usr/local/bin`. This differs from "binaries in `/usr/local/bin`" because `mac-run` finds `macui`, `rrsync` and the `AXe/` folder beside its real executable.
- VM: the code in `/usr/local/lib/mac-node`, root-owned, with small wrappers `mac-node-mcp` and `mac-test` in `/usr/local/bin`.

### On the Mac, as the admin user

```bash
git clone <this repository> mac-node && cd mac-node
umask 022
make dist
sudo install/mac.sh
```

`make dist` builds the three Swift products, configures `rrsync` to use Homebrew's rsync and fetches the pinned AXe. `sudo install/mac.sh` copies them into `/usr/local/libexec/mac-node`, links them in `/usr/local/bin` and creates the missing folders under `/Volumes/Build`.

Then, in this order:

1. **Approve `macui`.** Over Screen Sharing, as builder at the console, run `mac-test doctor --interactive` (or `/usr/local/bin/mac-run doctor --interactive` on the Mac itself) and allow Accessibility and Screen Recording for `/usr/local/libexec/mac-node/macui` in the dialogs. These grants are lost on every reinstall, because the ad-hoc signature of `macui` changes; repeat this step after each `sudo install/mac.sh`.
2. **Golden simulators.** Move builder's simulator device set to `/Volumes/Build/sims/Devices` as described in `docs/mac-run.md` (Simulator pool, Where devices live). Then, as builder at the console: `/usr/local/bin/mac-run sims-setup`.
3. **Restrict the key.** `sudo install/mac.sh authorize-key` first checks that `mac-node-dispatch` answers `mac-run status` as builder. It then adds `command="/usr/local/bin/mac-node-dispatch",` in front of the single line of builder's `authorized_keys` that has `from="192.168.1.172"`, after copying the file to `authorized_keys.mac-node-backup-<timestamp>` beside it. It prints the backup path and a rollback line (`sudo -u builder /bin/cp -p <backup> <authorized_keys>`). It warns when that line has no `restrict` option. Running it again does nothing.

### On the VM, as `rhif`

```bash
git clone <this repository> mac-node && cd mac-node
umask 022
make dist
sudo install/vm.sh
```

This installs the wrappers, the six systemd units (the three timers are enabled and started), the `mac-node` MCP server for Claude Code (user `paseo`, user scope) and a `[mcp_servers.mac-node]` table in paseo's `~/.codex/config.toml`.

Do not use `/etc/claude-code/managed-mcp.json`. It takes exclusive control of MCP servers, turns off Playwright and makes Claude Code exit when launched with `--mcp-config`. `doctor` fails if the file exists.

Finally, as `paseo` on the VM: `mac-test doctor`.

## Using it

### MCP tools

| Tool | What it does |
|---|---|
| `mac_status` | Is the Mac reachable, who holds each resource, queue, free disk, Xcode version, Wi-Fi, memory pressure |
| `mac_build` | `path`, `platform` (`macos`, `ios-sim`), optional `scheme`, `device`. Syncs, queues a build, returns `job_id` |
| `mac_test` | As `mac_build`, plus `kind` (`package`, `unit`, `ui`, `all`) and optional `only` |
| `mac_job` | `job_id`, `wait_seconds` (0 to 60): state and new log lines |
| `mac_results` | Summary, failures with file and line, failure screenshots |
| `mac_cancel` | Stops a job |
| `mac_gc` | The regular cleanup; `dry_run` defaults to true |
| `ui_session_start`, `ui_session_end` | Take and release the Mac desktop or an iOS simulator for an interactive session (2 minutes idle, 20 minutes at most) |
| `app_launch`, `app_terminate`, `app_reset` | Control the app in the session |
| `screenshot`, `ui_tree`, `logs` | Look at the app |
| `tap`, `click`, `type_text`, `press_key`, `scroll`, `swipe`, `wait_for` | Act on the app |
| `menu_select`, `window_resize` | macOS only |
| `open_url`, `set_location`, `push_notification`, `grant_permission`, `device` | iOS only |
| `set_appearance` | Both platforms |

Only paths under `~/.paseo/worktrees`, `~/dev` and `~/projects` are synced. The skill text in `agent-skill/mac-node/SKILL.md` tells agents how to use the tools.

### `mac-test`

```
mac-test status
mac-test build <path> --platform macos|ios-sim [--scheme S] [--device D]
mac-test test <path> --kind package|unit|ui|all --platform macos|ios-sim [--scheme S] [--device D] [--only X]...
mac-test gc [--dry-run] [--nightly | --weekly]
mac-test drain [--resume]
mac-test reap
mac-test doctor [--interactive]
```

Exit codes: 0 passed, 1 tests failed, 2 build failed, 3 Mac busy past the wait limit (jobs wait up to 20 minutes for a lock), 4 Mac unreachable, 5 cancelled, 64 usage error, 65 invalid input, 70 error, 130 interrupted. For `doctor`: 0 when no check fails, 1 when one fails, 4 when the Mac is unreachable. Results are copied to `~/screenshots/mac-test/<workspace-id>/<run-id>/`.

## Scheduled cleanup

Three systemd timers on the VM (units in `install/systemd`) call `mac-test`, which runs `mac-run` on the Mac:

| Timer | When | Command | What it does |
|---|---|---|---|
| `mac-node-reap` | 5 minutes after boot, then every 10 minutes | `mac-test reap` | Ends UI sessions whose keeper died and removes stale simulator copies |
| `mac-node-gc-nightly` | every day at 03:00 | `mac-test gc --nightly` | The regular rules plus the wipe of the CI `DerivedData` folders |
| `mac-node-gc-weekly` | Sundays at 04:00 | `mac-test gc --weekly` | The regular rules plus the package wipe and the crash-log and Xcode-leftover reports |

The timers are `Persistent=true`, so a run missed while the VM was off happens at the next start.

**This departs from the brief**, which asked for LaunchAgents on the Mac. macOS privacy protection (TCC) blocks launchd jobs from reading `/Volumes/Build`, and a Full Disk Access grant for `mac-run` would lapse at every reinstall. Processes started from an SSH session are not blocked, so the VM triggers the cleanup. It also lets the VM tell the Mac which workspaces' worktrees are gone, which only the VM knows.

### Alternative: LaunchAgents (untested)

The owner could run the schedules on the Mac instead:

- Put one LaunchAgent plist per schedule in builder's `~/Library/LaunchAgents`, running `/usr/local/bin/mac-run gc --nightly`, `/usr/local/bin/mac-run gc --weekly` and `/usr/local/bin/mac-run reap` at the times above.
- Grant Full Disk Access to `/usr/local/libexec/mac-node/mac-run` in System Settings. Grant it again after every reinstall.
- The Mac cannot apply the "worktree gone on the VM" rule: without `--gone-workspace` that rule never fires, and such workspaces wait for the 7-day rule.

Nothing in this repository installs or tests this route. If you use it, disable the VM timers (`sudo systemctl disable --now mac-node-gc-nightly.timer mac-node-gc-weekly.timer mac-node-reap.timer`) so two schedules do not run.

## Cleanup rules

All thresholds are fixed. `gc` applies these in order:

1. Workspaces whose worktree no longer exists on the VM are deleted (the VM names them with `--gone-workspace`). CI workspaces are never deleted by this rule.
2. Workspaces unused for 7 days are deleted.
3. In each workspace the newest 5 result folders are kept; older ones are deleted, except failures younger than 14 days.
4. While less than 150 GB are free, `DerivedData` folders are deleted, least recently used workspace first, until 150 GB are free.
5. Job and session records that ended more than 14 days ago are deleted.

The nightly run also wipes `DerivedData` of workspaces marked `client: ci`, so the 04:30 CI build is clean. The weekly run also empties the shared package folders (`packages/xcode`, `packages/swiftpm`) when no build holds the `build` lock.

A workspace is skipped (and logged) when a job holds its lock or a live UI session uses it. Everything deleted or skipped is appended to `/Volumes/Build/mac-test/gc.log`.

Only reported, never deleted, because they are outside the deletion roots: builder's crash logs (`~/Library/Logs/DiagnosticReports`) and the leftovers in `~/Library/Developer` (`XCTestDevices`, `Xcode/DerivedData`, `CoreSimulator/Caches`). The weekly run prints their size and entry count; clean them by hand. The folder `/Volumes/Build/mac-test/ci` is never touched. CI workspaces are those created with `--client ci` (the template does this).

`mac-test gc --dry-run` (or `mac_gc` with `dry_run` true) lists what would happen and changes nothing but `gc.log`.

## doctor

`mac-test doctor` runs 10 checks on the VM, then 19 on the Mac when it answers, and prints a fix for each problem. `--interactive` also makes `macui` show its Accessibility and Screen Recording dialogs, so run it only while watching the Mac's console over Screen Sharing.

- VM: `ssh-alias`, `host-key`, `egress-rule`, `mac-reachable`, `forced-command`, `vm-install`, `mcp-registered`, `no-managed-mcp`, `timers`, `dev-mode`.
- Mac: `mac-ip`, `build-volume`, `folders`, `console-user`, `screen-awake`, `display`, `automation-mode`, `wifi`, `xcode`, `ios-runtime`, `simulators`, `installed-tools`, `macui-permissions`, `authorized-key`, `ssd-temperature`, `memory-pressure`, `free-disk`, `last-cleanup`, `drain`.

## Maintenance

Before restarting or updating the Mac: `mac-test drain`. It stops new jobs and sessions (they fail with exit 75) and prints the running jobs and active sessions; repeat it until `safe_to_restart` is true. Afterwards: `mac-test drain --resume`. `doctor` warns while the Mac is draining.

## Security notes and known risks

Enforced:

- The dispatcher allows only the `mac-run` subcommands in `DispatchPolicy`, and `rrsync` limited to the workspaces folder. It never runs the client's command through a shell and logs every request.
- The VM syncs only paths that resolve, after symlinks, under `~/.paseo/worktrees`, `~/dev` or `~/projects`, and skips `.git`, `.claude/worktrees`, `.env*`, `*.pem`, `*.p12`, `*.key`, `id_*`, `DerivedData`, `.build`, `build/` and `node_modules`.
- All deletion goes through one routine confined to `/Volumes/Build/mac-test`: it checks the real path, follows no symlinks and moves the target into a trash folder on the same volume before removing it.
- `macui` acts only on the app under test; installed binaries are root-owned; external tools are pinned to exact versions.

Not fixed here; the owner should know:

- **builder can undo the forced command.** builder owns `~/.ssh/authorized_keys` and can edit it, so a process running as builder can remove the `command=` option. The fix is a root-owned key file for builder through sshd's `AuthorizedKeysFile` (for example `/etc/ssh/authorized_keys/%u`, owned by root). This is not done.
- **The GitHub runner probably has the same TCC problem.** It lives in `/Volumes/Build/actions-runner`, so its launchd service probably cannot read the volume. Granting Full Disk Access to the runner binary is an untested suggestion.

## Development mode

Until the forced command is installed, set `MAC_NODE_DEV_DISPATCH` on the VM to the path of a `mac-node-dispatch` binary relative to builder's home (for example `mac-node-dev/lead/.build/release/mac-node-dispatch`). The client then runs `scripts/dispatch-over-ssh.sh`, which passes the command to that binary over ssh as sshd would. `doctor` warns (`dev-mode`) while the variable is set. The root-owned helper `mac-dev` (`push`, `run`, `pull`) copies a development build to the Mac and runs commands there; it is temporary.

## Docs

- `docs/mac-run.md`: the contract of `mac-run`.
- `docs/macui.md`: the contract of `macui`.
- `agent-skill/mac-node/SKILL.md`: the skill text for agents.
- `ci/mac-app.yml`: the workflow template for client repos.
