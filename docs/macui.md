# macui

Contract of the `macui` command line. `mac-run ui` is its only client in production; this document is for whoever changes either of them.


## Purpose

`macui` launches one macOS app and acts on it for a UI session: screenshots, the accessibility tree, clicks, keys, text, scrolling, menus, window size. Its one rule is that it never acts on anything but that app. Every command except `launch`, `permissions` and `--version` is told the app (a pid, a bundle identifier and the path of the `.app`) and refuses (exit 77) when the process, the screen point or the accessibility element it would touch is not that app. `mac-run` takes the three values from the session's state, never from a client option.

`macui` is the fallback driver of macOS sessions. By default `mac-run` acts on the app through the XCTest driver (see [mac-run](mac-run.md#the-xctest-driver) and [xcdriver](xcdriver.md)), which needs none of the privacy grants below; `macui` still launches and terminates the app in every session (neither needs a grant), and carries out the other commands only for a session started with `--driver macui`.

`macui` sits beside `mac-run` (see mac-run.md, Tools beside mac-run). Version: `macui --version` prints `{"version": "0.5.0"}`.

## Output and errors

- Success: one JSON object on one line on stdout, exit 0. Keys are snake_case and sorted; absent optional fields are omitted. `--help` prints usage (not JSON).
- Errors: one line `macui: <message>` on stderr, nothing on stdout.

| Exit | Meaning |
| --- | --- |
| 0 | Success |
| 64 | Usage error: unknown command or option, missing option or value, option given twice (unless repeatable), `press` without exactly one of `--id` or `--label`, `scroll` with only one of `--x` and `--y` |
| 65 | Invalid input: a bad value, an element that was not found, or several elements that match |
| 69 | A permission is missing: Accessibility or Screen Recording |
| 70 | Internal failure |
| 77 | Refused: the target is not the app under test |

## Commands

Free-form values (`--bundle-id`, `--id`, `--label`, `--item`) are rejected (65) when empty, starting with `-`, or containing NUL, `\n` or `\r`. Paths (`--app`, `--home`, `--output-log`, `--output`, `--text-file`, `--app-path`) must be absolute; `--app` and `--app-path` must end in `.app`. An option value is always the next argument.

| Command | Output |
| --- | --- |
| `--version` | `{"version": "0.5.0"}` |
| `permissions [--prompt]` | `{"accessibility": false, "screen_recording": false, "responsibility": "disclaimed"}` |
| `launch --app <path.app> --home <dir> --output-log <file> [--arg A]...` | `{"bundle_id": "dev.example.app", "pid": 4242}` |

`launch` starts a new instance of the app with `/usr/bin/open -n -a`, with its standard output and error appended to `--output-log`, `CFFIXED_USER_HOME` set to `--home` (created if missing) and `OS_ACTIVITY_DT_MODE=YES` (so `os_log` output reaches standard error), and the `--arg` values after `--args` (these may start with `-`, but not be empty or contain NUL or line breaks). The new instance is the running application with the app's bundle identifier, an executable inside the app, and a pid that did not exist before the launch; it is looked for up to 15 s, else exit 70. `launch` needs no permission and has nothing to guard: it starts exactly the `.app` it is given.

Target-bound commands all take `--pid <2..2147483647> --bundle-id <id> --app-path <path.app>`:

| Command | Options | Does | Output |
| --- | --- | --- | --- |
| `terminate` | | Asks the app to quit; forces it after 5 s (error 70 if it still runs 2 s later). It waits on the process itself (`kill(pid, 0)` failing with `ESRCH`, polled every 0.2 s), not on `NSRunningApplication.isTerminated`, which only changes through a run loop this tool never runs. A process that has exited fails the identity check (77) | `{"action": "terminate"}` |
| `capture` | `--output <png>` | Writes the **capture area** as a PNG (ScreenCaptureKit, one pixel per point, no cursor, only the app's own windows drawn). The capture area is the app's main window plus every other normal (layer 0) on-screen window of the app that meets it, such as a popover or a sheet, as one rectangle clamped to the screen that holds most of the main window. The main window is the first normal window of the app, front to back, that does not lie within 2 points of a larger normal window of the app behind it (so a popover over its window is not main, and a separate window in front is). Tooltips and menus are not at layer 0 and never join | `{"action": "capture", "window": {x, y, width, height}}`, the capture area's frame in screen points; the area changes when a popover opens or closes |
| `tree` | `[--max-depth 1..50]` (50) | Reads the app's accessibility tree | `{"action": "tree", "window": {x, y, width, height}, "tree": [<root>]}`; `window` is the capture area's frame in screen points, as in `capture` |
| `press` | `--id I` or `--label L` | Presses one element | `{"action": "press", "method": "ax_press" or "click"}` |
| `click` | `--x N --y N` | Left click at a point of the capture area | `{"action": "click"}` |
| `type` | `--text-file <file>` | Types the file's UTF-8 text | `{"action": "type"}` |
| `key` | `--key K [--modifier M]...` | Presses a key | `{"action": "key"}` |
| `scroll` | `--direction up\|down\|left\|right [--amount 1..20] [--x N --y N]` | Scrolls (5 lines per amount, default 3) | `{"action": "scroll"}` |
| `menu` | `--item A [--item B]...` (1 to 6) | Presses the item reached from the menu bar by these titles | `{"action": "menu"}` |
| `resize` | `--width N --height N` (200 to 4000) | Sets the size of the app's focused, else main (accessibility), window, which can differ from the capture area's main window when the app has several windows | `{"action": "resize"}` |

- A tree node is `{role, subrole?, identifier?, label?, value?, frame: {x, y, width, height}, enabled, children}`. `label` is the accessibility description, else the title, else, for role `AXStaticText` only, the value (SwiftUI `Text` on macOS exposes its string only as the value). Frames are in global screen points, origin at the top left of the main display. `--id` and `--label` match `identifier` and `label` exactly.
- `--x`/`--y` of `click` and `scroll` are points relative to the top left corner of the capture area (0 to 10000). A `scroll` without a point aims at the middle of the area's main window.
- `key` names: `return`, `escape`, `tab`, `space`, `delete`, `forward-delete`, `up`, `down`, `left`, `right`, `home`, `end`, `page-up`, `page-down`, `equal`, `minus`, `comma`, `period`, `slash`, `left-bracket`, `right-bracket`, `semicolon`, `quote`, `backslash`, `grave`, `a` to `z`, `0` to `9` (US layout key codes); modifiers `cmd`, `shift`, `option`, `control`.
- `type` posts the text in pieces of at most 20 UTF-16 units without splitting a character.
- `press` uses the element's `AXPress` action. An element without one is clicked at the centre of its frame, after the point check below; `method` says which happened.

## Order of checks

Every target-bound command runs its checks in this order and stops at the first failure:

1. Identity, on every call (also `type` and `key`; nothing is remembered between calls).
2. Refusals that need no permission: the window part of the point check (`click`, `scroll`).
3. Permission: Accessibility for `tree`, `press`, `click`, `type`, `key`, `scroll`, `menu`, `resize`; Screen Recording for `capture` (exit 69).
4. Refusals that need Accessibility: the hit test of the point check (`click`, `scroll`).
5. The action. Its own refusals come here: the element's owner (`press`, `menu`, `resize`), the hit test of the point under `press`'s click fallback, and, for `capture`, the app having no window on screen.

| Command | Checks |
| --- | --- |
| `terminate` | identity |
| `capture` | identity, Screen Recording, then no window refused |
| `click`, `scroll` | identity, point (window part), Accessibility, point (hit test) |
| `tree`, `press`, `type`, `key`, `menu`, `resize` | identity, Accessibility, then element ownership where it applies |

So a refusal for identity or for the window part of a point is observable on a Mac where nothing has been granted; a refusal for the hit test, for element ownership, and `capture` finding no window, are only reached with the permission.

## Refusal rules

- Identity: the process with the pid must be running, its bundle identifier must equal `--bundle-id`, and its executable (symlinks resolved) must be inside `--app-path` (symlinks resolved). A process that exited, or whose pid another program reused, fails the first or the second test. Messages: `Process N is not running`, `... has bundle id X, expected Y`, `... runs <path>, outside <app>`.
- Point (`click`, `scroll`, and the click that `press` falls back to), in two parts. Window part, no permission: the point is converted to screen coordinates from the origin of the [capture area](#commands); an app with no normal window on screen is refused: `<app> has no window on screen`. The on-screen windows are then read front to back. The first normal window (layer 0) that contains the point must belong to the pid, else `Point (x, y) lands on <owner>'s window, not on a window of <app>`; a point on no normal window is refused (`Point (x, y) is not on a window of <app>`). Windows at other layers are not examined here, because the Dock (layer 20) and Notification Center (layer 23) each keep a full-display window on screen at all times that takes no clicks, so a rule on windows in front would refuse every point. Hit test part, after the Accessibility permission check: `AXUIElementCopyElementAtPosition` on the system-wide element asks the window server what is really under the point, and the pid of that element must equal the pid, else `Point (x, y) lands on <owner>'s element, not on <app>` (`<owner>` is the process name of that pid). An accessibility error at the point (or on reading the element's pid) is refused with `Cannot tell what is at point (x, y): accessibility error <code>`. A real dialog, the visible Dock or an open Notification Center panel in front of the point therefore still refuse it.
- Element ownership: `press` searches only the accessibility tree of the pid; the match must be unique (0 or several matches: 65) and the element's own pid must equal the pid, else refused. `resize` checks the window's owner the same way.
- Menu: `menu` walks only the menu bar of the target application (`AXMenuBar` of the pid), item by item by title; every item found must belong to the pid, else refused. A missing title is 65.
- Keys and text: events are posted to the pid (`CGEvent.postToPid`), not to the system, so they cannot reach another app even if focus moves, and identity is checked again before each. Mouse events (`click`, `scroll`) go to the screen at a point that passed the point check.
- Inputs are validated so no value can be read as an option, and `mac-run` always passes free text after the option that owns it.

## Permissions and the responsibility disclaim

Accessibility and Screen Recording are macOS privacy permissions (TCC). A process started over SSH is attributed to `sshd-keygen-wrapper`, so a grant to `macui` itself would not be consulted. To fix that, `macui` re-executes itself at startup, unless the environment has `MACUI_DISCLAIMED=1`, with `posix_spawn` and the private libsystem attribute `responsibility_spawnattrs_setdisclaim` (looked up with `dlsym`, so a system without it is not a link error); the copy has `MACUI_DISCLAIMED=1`, inherits stdin, stdout and stderr, and its exit status becomes the parent's. TCC then checks `macui`'s own grants.

The disclaim is non-fatal. If the symbol is missing or the spawn fails, `macui` carries on in the same process and `permissions` reports `"responsibility": "inherited"`. It reports `"disclaimed"` when it runs as the re-executed copy. Check this field first when a grant seems to have no effect.

`permissions` prints the state of both permissions without changing anything. `permissions --prompt` asks macOS to show its dialogs for what is missing. The dialogs appear on the Mac's console desktop and the owner of the Mac must answer them there, so it is meant to be run by a person (an installer or doctor check), not by a client. Grants are made to the `macui` executable in System Settings > Privacy & Security. The signature is ad hoc, so macOS ties a grant to the exact build and every install voids it. After every install, remove the old `macui` entry under Accessibility and under Screen Recording first (an entry that is still listed for the same path but belongs to an earlier build silently does nothing, and `mac-test doctor` says so), then add the installed `macui` again. Without them, commands that need them exit 69 with `Accessibility permission is missing for macui; ...` or `Screen Recording permission is missing for macui; ...`; `mac-run` reports that as exit 70.

macOS also shows a screen-capture alert for `macui`. `capture` uses ScreenCaptureKit (`SCScreenshotManager`) on the app's window without the system's private window picker, and macOS asks once per executable path whether that is allowed ("... is requesting to bypass the system private window picker ..."). The alert names `com.apple.sshd-session` because `macui` is not an app bundle. It does not block the capture, but it stays on the Mac's screen until someone answers it, and while it is up it can swallow clicks meant for the app: `mac-run` therefore refuses to start a macOS UI test run or to launch the app of a session while a `UserNotificationCenter` window is on screen (see Desktop preparation in [mac-run](mac-run.md#desktop-preparation)). Answer Allow at the Mac. macOS records the answer per executable path in replayd's `~/Library/Group Containers/group.com.apple.replayd/ScreenCaptureApprovals.plist` (`kScreenCapturePrivacyHintDate` is when it asks again, about monthly), so the installed `macui` in `/usr/local/libexec/mac-node` gets its own first alert, apart from a development build. `mac-test doctor` reports an approval that is missing or due.

### Signing

By default `macui` is ad-hoc signed by the linker, and macOS ties the grants of an ad-hoc binary to its exact build, so each `make dist` and install voids them. `make dist SIGN_IDENTITY="Developer ID Application: Name (TEAMID)"` instead runs `codesign --force --sign <identity> --identifier com.mac-node.macui --timestamp` on `macui` (find the name with `security find-identity -v -p codesigning`); the secure timestamp keeps the signature valid after the certificate expires, so codesign fails when Apple's timestamp server cannot be reached, and it also fails over SSH while the keychain is locked (`security unlock-keychain` first). It never falls back to ad-hoc. The grants are then given once and survive upgrades while the identity and the identifier stay the same. This is unverified on this Mac until the owner's install, because the certificate is in the admin's keychain, not builder's. `mac-run` and `mac-node-dispatch` stay ad-hoc: no privacy grant depends on them. The identifier does not affect the disclaim: `macui` re-executes itself by path with `posix_spawn` and nothing in it reads its signing identifier.

## What has been run

On the real Mac (macOS 27), with `macui` 0.4.0 and then 0.5.0, both granted Accessibility and Screen Recording, through `mac-run` sessions: `launch`, `capture` (the window only, also when another window covers it), `tree`, `press`, `click` by coordinate (0.5.0), `type`, `key`, `scroll`, `menu`, `resize` and `terminate` (0.5.0) all ran.

Refusals seen live: a point on Finder's window (`lands on Finder's window`) and a point covered by a `UserNotificationCenter` dialog. On macOS 27 the Dock and Notification Center keep full-display windows at layers 20 and 23, which is why 0.5.0 asks the accessibility hit test what is under a point instead of ruling on windows in front.

Without a permission, measured over SSH: listing windows and apps works with none; `AXIsProcessTrusted()` and `CGPreflightScreenCaptureAccess()` are false and an accessibility read fails; `macui permissions` reports `"responsibility": "disclaimed"`; `/usr/bin/log show` is denied for `builder`, which is why `mac-run ui logs` returns the app's own captured output.

The argument parsing, the identity, point and element-ownership rules, the check order, the key table, the text chunking and the screenshot geometry are also unit tested without a desktop (`Tests/UICoreTests`); the code that calls ApplicationServices, ScreenCaptureKit and `open` is not.
