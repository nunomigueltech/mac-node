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
   - `mac_test` with `kind: hidden-ui` (Carrel Writer on macOS only) runs UI tests in hidden copies of the app, several at once, without waiting for the desktop. Choose it over `kind: ui` for the tests of a screen you are changing. Its screenshots show the cursor as a live app's do, but a test cannot ask for the cursor's name. It runs the accessibility audit (`performAccessibilityAudit()`) with Apple's engine inside the copy: a finding there is a real one to fix, but a pass does not check hit regions and is not the run on the real desktop. A failure that says `Not supported in a hidden copy` is a test a copy cannot run (for example `press(forDuration:thenDragTo:)`): run that test with `kind: ui`. Doubt any other surprising failure the same way before you change code. Tests that drive another app (Finder, a browser) or use `NSWorkspace` need `kind: ui`. A `hidden-ui` run does not replace the full `ui` run.
2. Do not run a whole `ui` kind while you are still changing code.
3. The whole suite runs once, at the end. If the repo's CI runs the UI suites on pull requests that are ready for review (its AGENTS.md says so), open the pull request as a draft, mark it ready when your targeted tests pass, and let that CI run be the full run; do not also run the whole suite yourself. A pull request stacked on another branch gets that run only after it targets `main` and you rebase it onto `main` and push; until then targeted `only` runs are its check. In a repo with no such CI, run the whole `ui` kind once before you report done.

A macOS UI run re-runs once, in a new `xcodebuild` run, the tests that failed only with `Failed to look up screen N` (the Mac's display changed during the run, for example when the owner connected with Screen Sharing). `mac_results` reports it in `warnings`; a test counts as passed only if the re-run passed it. Such a run can take up to about twice as long. Do not re-run those tests yourself.

A UI test that runs longer than its time limit (300 s by default) fails by name; raise the limit per call with `test_timeout_seconds`, up to 600 s.

`mac_build` is for a build without tests. Pass `path` (a folder under `~/.paseo/worktrees`, `~/dev` or `~/projects`), `platform` (`macos` or `ios-sim`) and, when needed, `scheme`, `device` (`iphone` by default, `ipad`) and `only` (narrows a test run). A build uses the build slot, so it does not wait behind UI tests.

## Follow a job

1. `mac_build` or `mac_test` syncs your files and returns a `job_id` at once.
2. Call `mac_wait` with the `job_id`. While the result has `next`, call `mac_wait` again with those ids. It takes up to 4 job and session ids and returns when one of them ends. Never use `sleep`, `mac_job` or `screenshot` to wait.
3. The finished item carries what `mac_results` returns, with the failure previews. `outcome` is `passed`, `tests_failed`, `build_failed`, `lock_timeout` (the job waited too long for the Mac), `cancelled` or `error`. If it says `results_pending`, call `mac_results`.
4. `mac_job` shows one job's state and, with `include_log: true`, the new log lines. Use it when you want the log, not to wait.
5. `mac_cancel` stops a job you no longer need. `mac_status` shows who holds the Mac's resources and how long the queue is.

A test process that holds more than 4 GB of memory is stopped and the job ends `tests_failed`, with a message naming the process and, if known, the test. It is your test or app that did it: find the runaway allocation or hang before you run it again.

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

When the Mac is draining, a new job or session fails with exit 75. Wait several minutes before you try again, and do not loop. Jobs and sessions that already exist keep running. The owner may be updating mac-node: never run `mac-test drain --resume` yourself.

## A step for the owner at the Mac is not a failure

If a macOS UI tool or run fails saying `macui` lacks Accessibility or Screen Recording, or that a system dialog is on the desktop and someone at the Mac must answer it, or that the out-of-memory window is open and the owner must close it, the fix is a step only the owner can do at the Mac. It is not a bug and not a test failure.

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
2. `ui_session_start` with `target` `live` (first choice for Carrel Writer), `desktop` (`mac` is accepted) or `ios`, the job's id as `app_job_id`, and optionally `device` (iOS), `driver` (`desktop`) or `fixture` (`live`). A macOS session uses the XCTest driver (`driver` `xctest`, the default). It needs no grants at the Mac and takes about 1 s per tap. `macui` is the fallback.
   - `live` (Carrel Writer and its trial builds only) is a live app: a hidden copy of the macOS Debug app that does not take the desktop. Use it unless it cannot do what you need. It starts with an empty store or the `fixture` you name. It has only `screenshot`, `ui_tree`, `logs`, `app_launch`, `app_terminate`, `tap`, `click`, `type_text`, `press_key`, `wait_for`, `menu_select`, `window_resize`, `hover`, `menu_list`, `scroll`, `drag`, `set_appearance` and `audit` (no `app_reset`; `set_appearance` sets the look that this copy sees as the system's until the session ends, and a look the app sets itself still wins; `audit` is Apple's accessibility audit of the app as shown: `findings` and what was `skipped`; an audit that could not run is an error, never an empty list), and only there does `click` take `button: right`, `count: 2` and `modifiers`. `drag` also does drag and drop and list reordering; a refused drop is an error; a drag from the title bar moves the copy's window and one from an edge of a resizable window resizes it. `scroll` fails when nothing under the point can move that way. A right-click or a click on a pop-up button opens a menu: read it with `menu_list`, choose with `click` and the item's label, close it with escape. The arrows, `return` and `space` move in an open menu and choose. Pictures show the mouse cursor in the shape the app asks for, and `screenshot.cursor` names it (`arrow`, `iBeam`, `pointingHand` and the other `NSCursor` names, `custom` or `hidden`; absent until the pointer first moves and while it is outside every window): to check the cursor over a control, `hover` it and read both. SwiftUI's `Link` shows `arrow` here whatever it shows on a real desktop. `hover` or `click` on an item with a submenu opens it; `menu_list` and `menu_select` with a path also reach into the open menu. Alerts and confirmation dialogs show and are answered by clicking their buttons; open and save panels show as stand-ins (see below); the Spelling panel works, its language menu for the copy alone, but not its Learn and Define. While a dialog is open, answer it first: only it and the text-editing shortcuts act. `Enter Full Screen` and `Move & Resize` change only the copy's window. Items marked `available: false` are refused. `app_launch` starts the app again with launch arguments (`--name` or `--name=value` only, for example `--appearance=dark`; not remembered) and `app_terminate` quits it; a quit that a dialog holds ends with the app killed, and the result has a note. `app_launch` says `data: kept` or `data: new`: data is kept only if the app build supports `--kept-store`, so check persistence only after `kept`. The app's settings are never kept: the app empties them as it starts. If the app crashes, the session stays and `app_launch` starts it again. `window_resize` is limited in height by the Mac's screen, not in width, and fails in full screen. Option keys follow the Mac's keyboard layout; a dead key (option `e`) composes with the next `press_key`, not with `type_text`. After cmd-W, reopen the window with `menu_select` `["Window", "Carrel Writer"]`. It also runs while others use the desktop. It ends after 15 minutes without a call or 2 hours. A copy that holds more than 1 GB ends too, and the error says so. In an `open-panel` click a listed file, or press ⇧⌘G, type a path and press Return, then click `OKButton`; it opens only files of the copy itself, such as ones the app just saved, so you cannot bring in a file of your own (inserting your own picture works only in a `hidden-ui` test). A `save-panel` saves inside the copy's container.
   - **Keyboard** (live Mac app only): pass `keyboard_navigation: true` to `ui_session_start` or `app_launch` to check Tab and Shift-Tab with macOS's "Keyboard navigation" on, for that copy only. `ui_tree` shows `focused: true` on the element with the focus (none: the focus is on something the tree does not list). `app_launch` without the option keeps the session's value. If the error says keyboard navigation could not be turned on, a macOS change broke it: what Tab does is then not a fault of the app. Start without the option for other work, and tell the owner.
   - **Light iPhone copy** (Carrel Writer's iOS code, in about a second): `mac_build` with `platform` `mac-catalyst`, then `ui_session_start` with `target` `live` and that job's id. Its window has the points of an iPhone 17 Pro (402x874, compact width; pictures show them at 77 percent). Rows far off screen are not in the tree: scroll first. A click on an element that a bar or another view covers is refused, but not within one SwiftUI view: an overlay there gets the click and the result says success, so look at the picture after a click. It is not an iPhone: iPad idiom, mouse input, no phone keyboard or notch, menus drawn by the harness; its pictures say so. Use it for layout, flows, typing and iOS-only logic; use `ios` (the simulator) for touch, keyboard, safe areas, the looks of sheets and menus, and the final check. It refuses `drag`, `hover`, `audit`, `window_resize`, arrow, page, home, end and forward-delete keys, Option and fn, Shift-Tab, keys and typing with no text field focused (click one first), and every way out of the app (links, sharing, pickers, printing, mail).
   - A live session's start reply, or a `hidden-ui` job's warnings, may carry a note that macOS changed, or that menus are stand-ins because a check of private macOS parts failed. Pass the note on to the owner. Do not debug it from a client project.
3. If the desktop, the simulator slots or the live slots are taken, the session waits in line and `ui_session_start` returns the state `waiting` with your place. It waits in the same line as jobs, for up to 60 minutes. If you are waiting for the desktop for Carrel Writer, end the session and start a live app unless you need the real desktop.
   - Call `mac_wait` with the `session_id`, and again while the result has `next`; then call `screenshot`. The session gives up its place 120 s after the last poll, so call again at once.
4. If the session ends with `start_failed` and a message about the XCTest driver, or an action fails with `The XCTest driver failed`, call `ui_session_end` and start a new session with `driver` `macui`. That driver needs macui's Accessibility and Screen Recording grants, given at the Mac; if it fails for a missing grant, follow "A step for the owner at the Mac is not a failure". Under the XCTest driver a click is refused (77) when another window or a notification banner lies over the point; a screenshot is a crop of the screen, so such a window shows in it.
5. Act with `app_launch`, `app_terminate`, `app_reset`, `screenshot`, `ui_tree`, `logs`, `tap`, `click`, `type_text`, `press_key`, `scroll`, `swipe`, and `wait_for`. macOS only: `menu_select`, `window_resize`. iOS only: `open_url`, `set_location`, `push_notification`, `grant_permission`, `device`. iOS and live apps: `set_appearance` (in a `desktop` session, to test dark mode, have the app read a launch argument and set its own appearance). Target elements by accessibility identifier or label; use coordinates (pixels of the latest screenshot) only as a fallback.
6. On macOS `app_reset` only gives the app a fresh home directory. It does not clear a sandboxed app's container (`~/Library/Containers/<bundle id>`), so have the app clear its own data, for example on a launch argument.
7. **Always call `ui_session_end` when you finish**, also after an error. A session ends by itself after 2 minutes without a call and after 20 minutes in total (a live app: 15 minutes and 2 hours), but until then it blocks others from the desktop, a simulator slot or a live slot.

## Cleanup

`mac_gc` with `dry_run: true` (the default) lists what the Mac's cleanup would delete. The Mac cleans itself on a schedule; you rarely need it.

If a build or test fails in a way stale build products could explain (a signing, linking or "module compiled with a different version" error that the source does not explain), run it once with `clean: true` instead of asking the owner to delete anything on the Mac. It moves your workspace's DerivedData to the trash before the job builds. Do not use it routinely: it forces a full rebuild.

## Client repo rules (for AGENTS.md)

Paste this into the AGENTS.md of a repo that builds on the Mac, and adjust the lines about the pull request to what the repo's CI does:

```markdown
## Apple builds and tests

- Use the `mac_*` MCP tools (`mac_build`, `mac_test`, `mac_wait`, `mac_results`, `mac_cancel`) to build and test on the Mac. Never SSH to the Mac directly.
- While you build, test only what you just finished. Run `package` tests for package changes, then `mac_test` with `only` naming the UI tests for the screen or feature you changed. Do not run the whole `ui` kind while you are still changing code.
- When a UI test fails, look at the failure screenshot before changing code. Do not re-run a failing test unchanged.
- Use interactive sessions (`ui_session_start` and the UI tools) on macOS and on the iOS Simulator to look at your work as you go, and attach screenshots to the pull request for any UI change. A session never counts as passing.
- Open the pull request as a draft; the Mac workflow skips drafts. When your targeted tests pass, mark it ready for review. That starts the full run of the UI suites on macOS and iOS. "Done" means that run is green. A pull request stacked on another branch gets no Mac CI until it targets `main`: its targeted `only` runs are the check until then; after the parent merges, rebase it onto `main` and push, and that full run is "done". Do not also run the whole suite with `mac_test`.
- If the full run fails, read the failing tests with `gh run view <run-id> --log-failed`, fix them using targeted `mac_test` runs, and push once; the workflow runs again on a push to a ready pull request.
- In a stack, fix a failing test in the lowest pull request that has it, and do not mark the pull requests above it ready until that one is green.
- Every new feature gets an XCUITest. Use accessibility identifiers, and a launch argument that starts the app with a clean, empty data store.
- Every new screen's UI test runs the accessibility audit (`performAccessibilityAudit()`), and its findings are fixed in the app.
- A contrast finding that says `this text is cut off at the window edge` may be false: scroll the text into view, or enlarge the window, and run the audit again before you change the app.
- Always end UI sessions with `ui_session_end`.
- After `mac_build`, `mac_test`, or a UI session in the state `waiting`, call `mac_wait`, and again with the ids in `next` while the result has it. Never use `sleep`, `mac_job` or `screenshot` to wait. This includes implementation agents.
- Wait on CI with your harness's PR watch or a background `gh run watch <run-id> --exit-status`, never `sleep` loops.
- "Mac unreachable" or "busy" means wait and retry, or do other work in the meantime. It is not a test failure.
```
