# Instructions for agents working on mac-node

This file is for agents who change this repository. Agents who only use mac-node read [`agent-skill/mac-node/SKILL.md`](agent-skill/mac-node/SKILL.md).

## What this repo is

mac-node lets agents on a Linux VM build, test and drive native macOS and iOS apps on a Mac mini. `mac-run` on the Mac owns every rule; the MCP server `mac-node-mcp`, the `mac-test` command and the GitHub runner are clients of it. Read [How it runs](README.md#how-it-runs) before changing anything.

## Layout and where things run

- `Sources/` and `Tests/`: the Swift package (`mac-run`, `mac-node-dispatch`, `macui` and their cores). It builds and tests only on the Mac.
- `HiddenUILayer/`: what `hidden-ui` jobs compile a client's UI tests against. It ships as sources, with `Sources/UICore`, `Sources/XCDriverCore` and `Sources/LiveCopyCore`, so those four import nothing else of the package. The client's test files never enter this repo.
- `vm/`: TypeScript that runs on the VM (`vm/src/mcp`, `vm/src/cli`, `vm/src/core`).
- `install/`: `mac.sh`, `vm.sh`, `common.sh`, the systemd units, and `update-mac-node.sh` with `update.conf.example` (the owner's update of both machines). `scripts/`: helper scripts. `Makefile`: `make dist`.
- `agent-skill/`: the skill text agents load. `.github/workflows/mac-app.yml`: the reusable CI workflow for client repos. `ci/`: the caller template for them. `fixtures/`: the small app and package used to test the service. `docs/`: the contracts of `mac-run`, `macui` and the XCTest driver.

## How to check your work

- VM code: `cd vm && npm run check` (type check, then tests).
- Swift code: the VM has no Swift toolchain. Build and test on the Mac in development mode (see [Development mode](README.md#development-mode)): copy the tree with `mac-dev push`, run `swift build` or `swift test` there with `mac-dev run`, and copy output back with `mac-dev pull`. Start the command with `mac-dev` (no `timeout`, `cd … &&` or pipe in front), or it runs inside the sandbox and cannot reach the Mac. The `mac-dev` helper is temporary and installed by the owner ([Installing the mac-dev helper](README.md#installing-the-mac-dev-helper)); if it is missing or fails, stop and tell the owner.
- Shell scripts: `sh -n <file>` for each script you touched.
- A change is not done until the checks that cover it have run. Paste their output in the PR.

## Updating the installed service

The owner updates the installed mac-node; agents never run `update-mac-node.sh`, an installer or `drain` for an update. Advise it after a merge that changes installed files: `Sources/`, `HiddenUILayer/`, `xcdriver/`, `scripts/`, `install/`, `Makefile`, `Package.swift` or `vm/`. Docs, tests and CI files need no update. Give these commands, run on the owner's own computer:

```bash
sh update-mac-node.sh --check    # what is new, and which configuration and connections are used
sh update-mac-node.sh            # update
sh update-mac-node.sh --rollback # put back what the last update replaced
```

- Connections are in the owner's `~/.config/mac-node/update.conf`, described in [`install/update.conf.example`](install/update.conf.example). You cannot read or edit it: tell the owner which key to change.
- Only a change to the Mac's files drains the Mac; a change to the VM's alone does not.
- After a failed run the advice is to run `update-mac-node.sh` again, not to resume the Mac by hand.
- Re-granting `macui` matters only for `driver: macui` sessions ([Install](README.md#install)).
- Running agents' MCP servers keep the old code until they are restarted.
- `update-mac-node.sh` does not install the skill: a change to `agent-skill/mac-node/SKILL.md` needs the owner's own approval.
- Setup, and the steps by hand when `update-mac-node.sh` cannot be used: README [Updating](README.md#updating).

## Rules that must not be broken

- Deletion on the Mac goes only through the confined-deletion routine (`ConfinedDeletion`), and only inside its roots: `/Volumes/Build/mac-test`, and these owner-approved places outside `/Volumes/Build`: the internal stage root `~/Library/Caches/mac-node/stage` (macOS UI test runners and `macui` sessions must run from the internal disk); the contents of the `mn-b`, `mn-d`, `mn-p` and `mn-q` folders in builder's temp folder, never anything else in it; and, as each macOS UI test job or session ends and while it holds `mac-desktop`, entries over 24 hours old in `testmanagerd`'s attachments folder and in the container `tmp` folder of each app and UI test runner in a test stage and of the session's app; and, while a live session holds a hidden copy slot, entries over 24 hours old in the container `tmp` folder of that slot's `com.carrelwriter.live-N` (N 1 to 4 for `live-slot-N`, 5 to 8 for `shared-slot-1` to `-4`); and, as each `hidden-ui` job ends, while it holds each free UI test copy slot in turn, entries over 24 hours old in the container `tmp` folder of that slot's `com.carrelwriter.uitest-N` (N 1 to 4 for `uitest-slot-N`, 5 to 8 for `shared-slot-1` to `-4`); in the `tmp` folders of both kinds of copy also the entries over 24 hours old inside `harness-saved` and `harness-provided`. What an interrupted deletion left in the `.trash` of any of these old-test-file folders is deleted at any age. Simulator copies are removed only through the simulator pool. See [The confined delete routine](docs/mac-run.md#the-confined-delete-routine) and [Deletion safety](docs/mac-run.md#deletion-safety).
- `mac-node-dispatch` runs only the allowlisted `mac-run` subcommands (`DispatchPolicy`) and `rrsync` limited to the workspaces folder. It never passes the client's command to a shell.
- `macui` acts only on the app under test.
- The harness of live sessions (`libInject.dylib`, `Sources/Inject*`) is never in a release build of an app: `mac-run` loads it into a copy when it starts it.
- Add no dependency without asking the owner. Pin every external tool and package to an exact version: no `@latest`, no `npx -y`.
- No secrets in the repo, logs, MCP config or tool results.
- The VM syncs only paths that resolve, after symlinks, under `~/.paseo/worktrees`, `~/dev` or `~/projects`, and keeps the skip list in [Security notes](README.md#security-notes-and-known-risks).
- Never change the signing settings of client projects.
- Never attach a self-hosted runner to the public mac-node repository: the Mac's runners serve the private client repos only.
- `.github/workflows/mac-app.yml` is public API: rename or remove an input only in a new major version.

## The owner does privileged steps

`sudo`, installing into `/usr/local`, privacy grants and anything clicked at the Mac's screen are the owner's. Write the script, then give the owner the exact step. Never ask for a password. Never click or dismiss a macOS privacy dialog. Never work around a sandbox or permission refusal: stop and report it. A step the owner must do at the Mac is not a failure of the code.

## Private macOS parts

Live sessions and `hidden-ui` tests use undocumented parts of macOS that any update can change. When hidden copies, menus, pictures, drags, panels or audits fail and no change in mac-node explains it, compare the Mac's macOS version (`mac-test doctor`) with the one at the top of [`docs/private-macos-parts.md`](docs/private-macos-parts.md), and read that document before you debug anything else. Do not rely on `doctor` reporting a change: one good start records the new version, and drags, hover, panels and the audit have no proof. Never weaken a safety check to make a new version pass. When you use a new private part, add a row there.

## macOS privacy rules that shape the design

- The default XCTest driver (`xcdriver/`) needs no privacy grant; `macui` is the fallback (`driver: macui`), so the grants below matter only for it.
- Privacy grants for an ad-hoc signed binary are tied to that exact build, so any rebuild of `macui` voids its Accessibility and Screen Recording grants. A change under `Sources/macui` or `Sources/UICore` relinks `macui`: batch such changes into one rebuild, compare `codesign -dvvv <macui> 2>&1 | grep CDHash` before and after a build, and tell the owner when it changes. After every install or upgrade the owner removes the old `macui` entries and adds the binary again ([Install](README.md#install), [Maintenance](README.md#maintenance)). macOS also shows a screen-capture alert for `macui` at its first capture and about monthly ([macui](docs/macui.md#permissions-and-the-responsibility-disclaim)).
- `/Volumes/Build` is a removable volume. A process that is its own responsible process (an app, a UI test runner, or `macui`, which disclaims its parent) triggers a consent prompt when it touches files there, and nobody answers it. Anything launched into the desktop session therefore runs from the internal stage, never from `/Volumes/Build`. Processes that stay children of the SSH session (`xcodebuild`, compilers, `mac-run`) are covered by sshd's Full Disk Access. See [The test stage](docs/mac-run.md#the-test-stage).
- launchd agents cannot reach `/Volumes/Build`, so jobs and session keepers are detached processes started from the SSH session, and schedules run from the VM.
- `xcodebuild` can only target simulators in the default device set, so that set is a link into `/Volumes/Build/sims` ([Simulator pool](docs/mac-run.md#simulator-pool)).
- A UI test that drives another app (Finder, a browser) closes every window it opened and deletes its files in teardown (`addTeardownBlock`), also when it fails; the Mac's desktop is shared. `mac-run` only reports windows the tests left open ([Desktop preparation](docs/mac-run.md#desktop-preparation)); it never closes them.
- A system dialog on the desktop swallows clicks. `mac-run` never clicks it; runs fail fast with a message naming the dialog instead of hanging ([Desktop preparation](docs/mac-run.md#desktop-preparation)).
- A macOS app follows the system appearance, which mac-node does not change. `set_appearance` fails with exit 65 in a desktop session; in a live app it changes what that one copy sees ([Live sessions](docs/mac-run.md#live-sessions)).

## Working method

- Prove risky platform behaviour with a small spike on the real Mac before designing around it. Unit tests with fakes are needed but prove nothing about macOS privacy, the desktop or simulators.
- Bound every remote command with a timeout.
- Run `gc` on the Mac only with `--dry-run` during development.
- Develop under `~/mac-node-dev` on the Mac and never use `sudo` there. Leave the Mac's desktop and `~/mac-node-dev` clean, and list anything you could not clean up.

## Pull requests

Follow the `pr-authoring` skill. When behaviour changes, update the docs in the same PR:

- `docs/mac-run.md` is the contract the VM client is built from; `docs/macui.md` is the contract of `macui`; `docs/xcdriver.md` is the contract of the XCTest session driver.
- `README.md`, where it describes what changed.
- `agent-skill/mac-node/SKILL.md`, when what agents may do changes.
