---
name: mac-node
description: Use when you need to build, test or drive a macOS or iOS app (Xcode project, Swift package, XCUITest) from the Linux VM. It runs the work on the Mac mini through the mac_* and ui_* MCP tools.
---

# mac-node

The Mac mini builds, tests and runs Apple apps for you; the VM cannot. You reach it only through the `mac-node` MCP tools. Never SSH to the Mac directly.

## Run the fastest check first

Order your checks `package`, then `unit`, then `ui`:

1. `mac_test` with `kind: package` for Swift package code (`swift test`, macOS only).
2. `mac_test` with `kind: unit`.
3. `mac_test` with `kind: ui`, on macOS, and on `ios-sim` when the change touches iOS.

A UI test that runs longer than its time limit (300 s by default) fails by name; raise the limit per call with `test_timeout_seconds`, up to 600 s.

`mac_build` is for a build without tests. Pass `path` (a folder under `~/.paseo/worktrees`, `~/dev` or `~/projects`), `platform` (`macos` or `ios-sim`) and, when needed, `scheme`, `device` (`iphone` by default, `ipad`) and `only` (narrows a test run).

## Follow a job

1. `mac_build` or `mac_test` syncs your files and returns a `job_id` at once.
2. Call `mac_job` with that `job_id` (it waits up to `wait_seconds`, at most 60) until the state is `finished`, `failed` or `cancelled`. Pass `include_log: true` to read the new log lines; by default it returns no log.
3. Call `mac_results` for the summary, failures with file and line, and failure screenshots.
4. `mac_cancel` stops a job you no longer need. `mac_status` shows who holds the Mac's resources and how long the queue is.

A job waits up to 20 minutes for the Mac's resources; the Mac is shared with CI and other agents.

## Unreachable or busy is not a failure

If a tool says the Mac is unreachable, busy, draining for maintenance, or `mac_job` reports `unreachable_retrying`, nothing is wrong with your code. Jobs keep running on the Mac when the connection drops. Wait and call again, or work on something else in the meantime. Do not report it as a test failure and do not change code because of it.

## A step for the owner at the Mac is not a failure

If a macOS UI tool or run fails saying `macui` lacks Accessibility or Screen Recording, or that a system dialog is on the desktop and someone at the Mac must answer it, the fix is a step only the owner can do at the Mac. It is not a bug and not a test failure. A macOS session uses the XCTest driver by default and needs no grant. Only a session started with `driver` `macui` needs `macui`'s Accessibility and Screen Recording grants, which the owner gives again after every mac-node upgrade; macOS's screen-capture alert for `macui` returns about monthly. If a session start or action fails with the XCTest-driver message, call `ui_session_end` and start a new session with `driver` `macui`.

1. Stop the macOS UI part of the work.
2. Relay the tool's message to the owner word for word. It contains the exact step.
3. Suggest `mac-test doctor`.
4. Carry on with work that does not need the Mac's desktop: builds, `package` and `unit` tests, iOS.

Do not retry in a loop, do not try to click or dismiss the dialog, and do not look for another way to control the Mac.

## When you are done

"Done" means the automated tests pass: `mac_test` finished with outcome `passed` on macOS, and on iOS where the change is relevant. Interactive sessions are for exploring and debugging. They never count as passing.

## Tests you write

- Every new feature gets an XCUITest.
- Give every element a test can touch an accessibility identifier, and find it by that identifier.
- Have the app start with a clean, empty data store when it gets a launch argument, and have the UI tests pass it.
- A UI test that drives another app (Finder, a browser) closes every window it opened and deletes its files in teardown (`addTeardownBlock`), also when it fails; the Mac's desktop is shared. `mac_results` shows `warnings` such as `Windows left open by the tests: Finder +2` when a test did not.

## Failures

Look at the failure screenshot (`failure_screenshots` in `mac_results`; open the file) before you change any code. Attach screenshots to your pull request for any UI change.

## Interactive sessions

Use a session to look at the app or reproduce a failure, never to prove it works.

1. Build the app with a passing `mac_build` or `mac_test` job.
2. `ui_session_start` with `target` `mac` or `ios`, the job's id as `app_job_id`, and optionally `device` (iOS) or `driver` (macOS). If the desktop or the simulator slots are taken, the session waits in line (CI jobs go first) and `ui_session_start` returns the state `waiting` with your place: run `mac-test wait-session <session_id>` as a background command, which keeps your place, and continue when it exits 0 (then call `screenshot`). The session gives up its place after 120 s without a poll, so do not leave a waiting session unpolled; any `ui` call or `mac-test wait-session` counts. `wait-session` reaches the Mac through the connection the MCP tools opened, so start it right after `ui_session_start`; if it exits 4, call `mac_status` once and start it again, do not loop. `mac-test wait-free mac|ios` only checks; it counts a free resource with someone in line as busy, so it is not a way to get a session. A macOS session uses the XCTest driver (`driver` `xctest`, the default), which needs no grants at the Mac. If the session ends with `start_failed` and a message about the XCTest driver, or an action fails with `The XCTest driver failed`, call `ui_session_end` and start a new session with `driver` `macui`: that driver needs macui's Accessibility and Screen Recording grants, given at the Mac, so if it fails for a missing grant, follow "A step for the owner at the Mac is not a failure". Under the XCTest driver a click is refused (77) when another window or a notification banner lies over the point; a screenshot is a crop of the screen, so such a window shows in it.
3. Act with `app_launch`, `app_terminate`, `app_reset`, `screenshot`, `ui_tree`, `logs`, `tap`, `click`, `type_text`, `press_key`, `scroll`, `swipe`, and `wait_for`. macOS only: `menu_select`, `window_resize`. iOS only: `open_url`, `set_location`, `push_notification`, `grant_permission`, `device`, `set_appearance` (to test dark mode on macOS, have the app read a launch argument and set its own appearance). Target elements by accessibility identifier or label; use coordinates (pixels of the latest screenshot) only as a fallback. On macOS `app_reset` only gives the app a fresh home directory; it does not clear a sandboxed app's container (`~/Library/Containers/<bundle id>/Data`), where such an app keeps its data, so have the app clear its own data (for example on a launch argument).
4. **Always call `ui_session_end` when you finish**, also after an error. A session ends by itself after 2 minutes without a call and after 20 minutes in total, but until then it blocks everyone else from the desktop or a simulator slot.

## Cleanup

`mac_gc` with `dry_run: true` (the default) lists what the Mac's cleanup would delete. The Mac cleans itself on a schedule; you rarely need it.

## Client repo rules (for AGENTS.md)

Paste this into the AGENTS.md of a repo that builds on the Mac:

```markdown
## Apple builds and tests

- Use the `mac_*` MCP tools (`mac_build`, `mac_test`, `mac_job`, `mac_results`, `mac_cancel`) to build and test on the Mac. Never SSH to the Mac directly.
- Run the fastest checks first: `package` tests, then `unit`, then `ui`.
- "Done" means the automated tests pass on macOS, and on iOS where the change is relevant. Interactive sessions (`ui_session_start` and the UI tools) are for exploring and debugging. They never count as passing.
- Every new feature gets an XCUITest. Use accessibility identifiers, and a launch argument that starts the app with a clean, empty data store.
- Every new screen's UI test runs the accessibility audit (`performAccessibilityAudit()`), and its findings are fixed in the app.
- Look at the failure screenshot before changing code. Attach screenshots to the pull request for any UI change.
- Always end UI sessions with `ui_session_end`.
- "Mac unreachable" or "busy" means wait and retry, or do other work in the meantime. It is not a test failure.
```
