---
name: mac-node
description: "Use when you need to build, test or drive a macOS or iOS app (Xcode project, Swift package, XCUITest) from the Linux VM. It runs the work on the Mac mini through the mac_* and ui_* MCP tools."
---

# mac-node

The Mac mini builds, tests and runs Apple apps for you; the VM cannot. You reach it only through the `mac-node` MCP tools. Never SSH to the Mac directly.

## Test what you just finished, not everything

The Mac has one desktop, shared by every macOS UI test, every interactive session, every agent and CI. A full UI suite run while you are still changing code takes that desktop from everyone and tells you little.

1. While you build, run only the tests for the part you just finished:
   - `mac_test` with `kind: package` for Swift package code (`swift test`, macOS only). It compiles in the build slot and runs the tests in a package slot, not on the desktop. Run package tests on the VM instead when the repo supports it.
   - `mac_test` with `kind: ui` and `only` naming the UI tests for the screen or feature you changed, on macOS, and on `ios-sim` when the change touches iOS. iOS tests use a simulator slot, not the desktop.
   - `mac_test` with `kind: unit` and `only`, when the app has a unit test target.
2. Do not run a whole `ui` kind while you are still changing code.
3. The whole suite runs once, at the end. If the repo's CI runs the UI suites on pull requests that are ready for review (its AGENTS.md says so), open the pull request as a draft, mark it ready when your targeted tests pass, and let that CI run be the full run; do not also run the whole suite yourself. A pull request stacked on another branch gets that run only after it targets `main` and you rebase it onto `main` and push; until then targeted `only` runs are its check. In a repo with no such CI, run the whole `ui` kind once before you report done.

A macOS UI run re-runs once, in a new `xcodebuild` run, the tests that failed only with `Failed to look up screen N` (the Mac's display changed during the run, for example when the owner connected with Screen Sharing). `mac_results` reports it in `warnings`; a test counts as passed only if the re-run passed it. Such a run can take up to about twice as long. Do not re-run those tests yourself.

A UI test that runs longer than its time limit (300 s by default) fails by name; raise the limit per call with `test_timeout_seconds`, up to 600 s.

`mac_build` is for a build without tests. Pass `path` (a folder under `~/.paseo/worktrees`, `~/dev` or `~/projects`), `platform` (`macos` or `ios-sim`) and, when needed, `scheme`, `device` (`iphone` by default, `ipad`) and `only` (narrows a test run). A build uses the build slot, so it does not wait behind UI tests.

## Follow a job

1. `mac_build` or `mac_test` syncs your files and returns a `job_id` at once.
2. Follow it with `mac-test wait`. A subagent's prompt cache expires after 5 minutes, so how you run it depends on what you are: if you are a subagent (started by another agent with its Agent tool), run `mac-test wait <job_id> --timeout 270` in the foreground with a command timeout of 330000 ms; on exit 6 run it again at once, until it exits with another code. Otherwise run `mac-test wait <job_id>` once as a background command. Never run a wait without that short `--timeout` in the foreground, or your harness cuts it off. Give the background command a timeout of at least 90 minutes (5400000 ms): a job can wait 60 minutes for the Mac and then run, and Claude Code stops background commands after 30 by default. It follows the job and prints one line when the state or message changes. When the job ends it prints the summary, the failures with file and line and the failure screenshots, like `mac_results`, and exits, so `mac_results` is not needed. Do not poll `mac_job` meanwhile.
3. The exit code tells the outcome: 0 passed, 1 tests failed, 2 build failed, 3 the job waited too long for the Mac, 5 cancelled, 6 the job has not ended within `--timeout` (run it again), 70 error. After 10 minutes with no connection to the Mac it exits 4 (with `--timeout`, also when the Mac is unreachable as the time runs out); the job keeps running, so call `mac_status` once and start the same wait command again. Killing `mac-test wait` leaves the job running; it exits 130.
4. `wait` reaches the Mac through the connection the MCP tools opened, so start it right after `mac_build` or `mac_test`.
5. Only if you cannot run `mac-test wait` as in step 2, call `mac_job` with the `job_id` (it waits up to `wait_seconds`, but at most about 40 s per call) until the state is `finished`, `failed` or `cancelled`. It returns no log by default. Pass `include_log: true` to read the new log lines when a job failed or when you want to follow its progress. Do not ask for the log on every poll. Then call `mac_results`.
6. `mac_cancel` stops a job you no longer need. `mac_status` shows who holds the Mac's resources and how long the queue is.

A job waits up to 60 minutes for the Mac's resources; the Mac is shared with CI and other agents. A CI job counts as submitted 15 minutes earlier than it was.

## When the Mac is busy, wait for it yourself

The Mac is shared, so finding it busy is normal. Handle it on your own; never stop to ask the owner whether to wait.

1. Call `mac_status` to see who holds the desktop, the simulators or the build slot, and how long the queue is.
2. Wait and retry. Check again every few minutes, using your harness's way of waiting (a background wait, a monitor or a scheduled wake-up), not a tight loop. Meanwhile do work that doesn't need the Mac.
3. If another agent has held the resource for more than about 10 minutes, message it (`SendMessage`, or Paseo's `send_agent_prompt`) and ask when it will finish or end its UI session. Find it with `ListAgents` or Paseo's `list_agents` by the name `mac_status` gives.
4. Never cancel, end or interfere with another agent's job or session.
5. Tell the owner only if the Mac stays unavailable for over 30 minutes and the holder doesn't answer. Say who holds it and since when.

A UI session that finds the desktop or a simulator slot taken waits in line for you; see "Interactive sessions".

## Unreachable is not a failure either

If a tool says the Mac is unreachable or draining for maintenance, or `mac_job` reports `unreachable_retrying`, nothing is wrong with your code. Jobs keep running on the Mac when the connection drops. Wait and call again, as above. Do not report it as a test failure, and do not change code because of it.

When the Mac is draining, a new job or session fails with exit 75. Wait several minutes before you try again, and do not loop. Jobs and sessions that already exist keep running.

## A step for the owner at the Mac is not a failure

If a macOS UI tool or run fails saying `macui` lacks Accessibility or Screen Recording, or that a system dialog is on the desktop and someone at the Mac must answer it, the fix is a step only the owner can do at the Mac. It is not a bug and not a test failure.

A macOS session uses the XCTest driver by default, which needs no grants. Only a session started with `driver` `macui` needs `macui`'s Accessibility and Screen Recording grants, which the owner gives again after every mac-node upgrade; macOS's screen-capture alert for `macui` returns about monthly. If a session start or action fails with the XCTest-driver message, call `ui_session_end` and start a new session with `driver` `macui`.

1. Stop the macOS UI part of the work.
2. Relay the tool's message to the owner word for word. It contains the exact step.
3. Suggest `mac-test doctor`.
4. Carry on with work that does not need the Mac's desktop: builds, `package` and `unit` tests, iOS.

Do not retry in a loop, do not try to click or dismiss the dialog, and do not look for another way to control the Mac.

## When you are done

"Done" means the automated tests pass on macOS, and on iOS where the change is relevant: the full run described under "Test what you just finished", green. Your targeted runs get you there; they are not the final word. Interactive sessions never count as passing.

## Tests you write

- Every new feature gets an XCUITest, and it may be long: one test can walk a whole feature from start to finish. Thorough beats short. Raise `test_timeout_seconds` when a test needs it.
- A UI test covers what needs the assembled app: that the screen shows the thing, the controls are wired, keyboard and focus, accessibility. A rule, calculation, format or saved value is tested in the package, where a test takes milliseconds and needs no desktop. If a UI test asserts a computed value, move that assertion down.
- Start from prepared data, not from clicks. Have the app open a named, ready-made data set when it gets a debug-only launch argument, built by package code, and have UI tests pass it. Only a test whose subject is creating a thing creates it through the UI. Every click costs about a second, and setup clicks are the bulk of most UI tests.
- Set the starting state in the test, through launch arguments. Have the app start with a clean, empty data store when it gets a launch argument, use a clean preferences suite when it gets another, and open its first window explicitly. Do not rely on what an earlier run left behind, and do not use a UI session as a reset.
- A sandboxed macOS app keeps its preferences, window state and data in one container, `~/Library/Containers/<bundle id>`. Every job, session, branch and CI run on the Mac shares it, so macOS may reopen windows another run left open. `app_reset` and a session's fresh home do not reach the container. Find the element you need by identifier and wait for it; do not assume which window opens first.
- Give every element a test can touch an accessibility identifier, and find it by that identifier.
- Run the accessibility audit (`performAccessibilityAudit()`) inside the feature's test, while the screen is open, not in a separate test that reopens the screen only to audit it.
- One test file per screen or feature. A single file for all UI tests makes every pull request conflict with every other.
- A UI test that drives another app (Finder, a browser) closes every window it opened and deletes its files in teardown (`addTeardownBlock`), also when it fails; the Mac's desktop is shared. `mac_results` shows `warnings` such as `Windows left open by the tests: Finder +2` when a test did not.

## Failures

Look at the failure screenshot (`failure_screenshots` in `mac_results`; open the file) before you change any code. Do not run a failing test again unchanged: it holds the desktop and tells you nothing new. Attach screenshots to your pull request for any UI change.

## Interactive sessions

Use a session to look at your work as you go, on macOS and on the iOS Simulator, to take screenshots for your pull request, or to reproduce a failure. Never use one to prove the app works, and never as a reset for a test.

1. Build the app with a passing `mac_build` or `mac_test` job.
2. `ui_session_start` with `target` `mac`, `live` or `ios`, the job's id as `app_job_id`, and optionally `device` (iOS), `driver` (`mac`) or `fixture` (`live`). A macOS session uses the XCTest driver (`driver` `xctest`, the default). It needs no grants at the Mac and takes about 1 s per tap. `macui` is the fallback.
   - `live` (Carrel Writer only) is a hidden copy of the macOS Debug app that does not take the desktop; prefer it for a look or a simple interaction. It starts with an empty store or the `fixture` you name. It has only `screenshot`, `ui_tree`, `tap`, `click`, `type_text`, `press_key`, `wait_for`, `menu_select`, `hover`, `menu_list`, `scroll` and `drag`, and only there does `click` take `button: right`, `count: 2` and `modifiers`. `drag` also does drag and drop and list reordering; a refused drop is an error, and so is a drag from the title bar or a window edge. `scroll` fails when nothing under the point can move that way. A right-click or a click on a pop-up button opens a menu: read it with `menu_list`, choose with `click` and the item's label, close it with escape. Items marked `available: false` are refused. To start the app again, start a new session. It also runs while others use the desktop. It ends after 15 minutes without a call or 2 hours.
3. If the desktop, the simulator slots or the live slots are taken, the session waits in line and `ui_session_start` returns the state `waiting` with your place. It waits in the same line as jobs, for up to 60 minutes.
   - A subagent's prompt cache expires after 5 minutes. If you are a subagent (started by another agent with its Agent tool), run `mac-test wait-session <session_id> --timeout 270` in the foreground with a command timeout of 330000 ms; on exit 3 run it again at once, until it exits with another code. Otherwise run `mac-test wait-session <session_id>` once as a background command. Never run it without that short `--timeout` in the foreground, or your harness cuts it off. Give the background command a timeout of at least 65 minutes (3900000 ms), or a harness that stops background commands at 30 minutes kills it and the session loses its place 120 s later. It keeps your place in line, and you continue when it exits 0 (then call `screenshot`).
   - It prints only when your place changes, so minutes of silence are normal.
   - The session gives up its place 120 s after the last poll, so do not leave a waiting session unpolled; any `ui` call or `mac-test wait-session` counts.
   - `wait-session` reaches the Mac through the connection the MCP tools opened, so start it right after `ui_session_start`. If it exits 4, call `mac_status` once and start it again; do not loop.
4. If the session ends with `start_failed` and a message about the XCTest driver, or an action fails with `The XCTest driver failed`, call `ui_session_end` and start a new session with `driver` `macui`. That driver needs macui's Accessibility and Screen Recording grants, given at the Mac; if it fails for a missing grant, follow "A step for the owner at the Mac is not a failure". Under the XCTest driver a click is refused (77) when another window or a notification banner lies over the point; a screenshot is a crop of the screen, so such a window shows in it.
5. Act with `app_launch`, `app_terminate`, `app_reset`, `screenshot`, `ui_tree`, `logs`, `tap`, `click`, `type_text`, `press_key`, `scroll`, `swipe`, and `wait_for`. macOS only: `menu_select`, `window_resize`. iOS only: `open_url`, `set_location`, `push_notification`, `grant_permission`, `device`, `set_appearance` (to test dark mode on macOS, have the app read a launch argument and set its own appearance). Target elements by accessibility identifier or label; use coordinates (pixels of the latest screenshot) only as a fallback.
6. On macOS `app_reset` only gives the app a fresh home directory. It does not clear a sandboxed app's container (`~/Library/Containers/<bundle id>`), so have the app clear its own data, for example on a launch argument.
7. **Always call `ui_session_end` when you finish**, also after an error. A session ends by itself after 2 minutes without a call and after 20 minutes in total (`live`: 15 minutes and 2 hours), but until then it blocks others from the desktop, a simulator slot or a live slot.

## Cleanup

`mac_gc` with `dry_run: true` (the default) lists what the Mac's cleanup would delete. The Mac cleans itself on a schedule; you rarely need it.

If a build or test fails in a way stale build products could explain (a signing, linking or "module compiled with a different version" error that the source does not explain), run it once with `clean: true` instead of asking the owner to delete anything on the Mac. It moves your workspace's DerivedData to the trash before the job builds. Do not use it routinely: it forces a full rebuild.

## Client repo rules (for AGENTS.md)

Paste this into the AGENTS.md of a repo that builds on the Mac, and adjust the lines about the pull request to what the repo's CI does:

```markdown
## Apple builds and tests

- Use the `mac_*` MCP tools (`mac_build`, `mac_test`, `mac_job`, `mac_results`, `mac_cancel`) to build and test on the Mac. Never SSH to the Mac directly.
- While you build, test only what you just finished. Run `package` tests for package changes, then `mac_test` with `only` naming the UI tests for the screen or feature you changed. Do not run the whole `ui` kind while you are still changing code.
- When a UI test fails, look at the failure screenshot before changing code. Do not re-run a failing test unchanged.
- Use interactive sessions (`ui_session_start` and the UI tools) on macOS and on the iOS Simulator to look at your work as you go, and attach screenshots to the pull request for any UI change. A session never counts as passing.
- Open the pull request as a draft; the Mac workflow skips drafts. When your targeted tests pass, mark it ready for review. That starts the full run of the UI suites on macOS and iOS. "Done" means that run is green. A pull request stacked on another branch gets no Mac CI until it targets `main`: its targeted `only` runs are the check until then; after the parent merges, rebase it onto `main` and push, and that full run is "done". Do not also run the whole suite with `mac_test`.
- If the full run fails, read the failing tests with `gh run view <run-id> --log-failed`, fix them using targeted `mac_test` runs, and push once; the workflow runs again on a push to a ready pull request.
- In a stack, fix a failing test in the lowest pull request that has it, and do not mark the pull requests above it ready until that one is green.
- Every new feature gets an XCUITest. Use accessibility identifiers, and a launch argument that starts the app with a clean, empty data store.
- Every new screen's UI test runs the accessibility audit (`performAccessibilityAudit()`), and its findings are fixed in the app.
- Always end UI sessions with `ui_session_end`.
- Follow a Mac job with `mac-test wait`, not by polling `mac_job`. A subagent's prompt cache expires after 5 minutes: if you are a subagent (started by another agent with its Agent tool), run `mac-test wait <job_id> --timeout 270` in the foreground with a command timeout of 330000 ms; on exit 6 run it again at once, until it exits with another code. Otherwise run `mac-test wait <job_id>` once as a background command. This includes implementation agents.
- A UI session in the state `waiting`: if you are a subagent, run `mac-test wait-session <session_id> --timeout 270` the same way, where exit 3 means run it again (the session loses its place 120 s after the last poll, so rerun at once). Otherwise run `mac-test wait-session <session_id>` once as a background command.
- Wait on CI with your harness's PR watch or a background `gh run watch <run-id> --exit-status`, never `sleep` loops.
- "Mac unreachable" or "busy" means wait and retry, or do other work in the meantime. It is not a test failure.
```
