# The XCTest driver

Contract of the XCTest session driver in `xcdriver/`. `mac-run` is its only client; this document is for whoever changes either of them. What a `mac-run` client sees of it (the `--driver` option, the exit codes, the advice on failure) is in [mac-run.md](mac-run.md#the-xctest-driver); how `macui` does the same work is in [macui.md](macui.md).

The driver is one UI test, `XCDriverSession.testServeSession`. `mac-run` runs it with `xcodebuild test-without-building` for the length of a macOS UI session. It takes one command at a time from a request file, runs it on the app under test through XCUITest and answers over loopback. The code that `mac-run` and the driver share (wire types, the banner rule, the scroll delta, the resize tolerance) is the package target `XCDriverCore`; the test and the host app are in `xcdriver/MacNodeXCDriver.xcodeproj`.

## Sandbox and permissions

The runner is sandboxed and ad-hoc signed: it reads anywhere and writes only into its own container. It needs no privacy grant (no Accessibility, no Screen Recording). It never launches or terminates the app: it attaches to the app by its URL, and `mac-run` starts and stops the app itself.

## Request and response

The driver is started with two environment variables, both required. Without either, the test fails with a message naming it.

| Variable | Meaning |
| --- | --- |
| `MACNODE_XCDRIVER_DIR` | The driver's folder. `request.json` is read from it and `stop` ends the session |
| `MACNODE_XCDRIVER_MAX_SECONDS` | The longest the session may run, in seconds |

A call is one request and one response:

1. `mac-run` makes a random token (32 bytes from `SecRandomCopyBytes`, as hex), listens on `127.0.0.1` with a port the system chooses and writes `<dir>/request.json` atomically (a temporary name, renamed), readable by the owner only.
2. The driver polls the file every 20 ms. A request is served once: the driver remembers the bytes of the last file it read and skips a file with the same bytes, whether it could decode them or not.
3. The driver runs the command and connects to the port. It sends the token and a newline, then the response as one line of JSON, and closes. When it cannot connect it logs and goes on with the next request.
4. `mac-run` accepts one connection, requires the token line and the request's `id`, decodes the response and removes `request.json`.

The request is `{id, port, token, command}`. `command` is `{"hello": {}}`, which the driver answers with an empty success, `{"macui": {"arguments": [...]}}`, or `{"drag": {...}}`. The `macui` form is the argument list of a target-bound `macui` command, its name first, then `--pid --bundle-id --app-path` and the command's options. The driver parses and validates the list with `MacUICommandLine`, the parser of `macui`, so the input rules are `macui`'s and are checked before anything else.

The `drag` form is a request of its own, because `macui` has no drag: `{pid, bundle_id, app_path, from, to, modifiers, hold_seconds}`. The first three name the app, as `--pid --bundle-id --app-path` do. `from` and `to` are each one of an element identifier, an element label or a window point (window points, which `mac-run` has converted from screenshot pixels). `modifiers` are `cmd`, `shift`, `option` or `control`; `hold_seconds` is 0 to 5, and `mac-run` has validated it. The labelled JSON, with the keys sorted here:

```json
{"command":{"drag":{"drag":{"app_path":"/Stage/App.app","bundle_id":"dev.example.app","from":{"element_identifier":{"identifier":"dragSource"}},"hold_seconds":1.5,"modifiers":["option"],"pid":4242,"to":{"window_point":{"point":{"x":120,"y":80}}}}}},"id":"r3","port":50123,"token":"t"}
```

An end is `{"element_identifier": {"identifier": "..."}}`, `{"element_label": {"label": "..."}}` or `{"window_point": {"point": {"x": 1, "y": 2}}}`.

A request whose `id`, `port` and `token` can be read but whose command cannot (a `command` this driver does not know) is answered 64 `Unknown command; this session's XCTest driver is older than mac-run: end the session and start a new one.`, so the call does not wait for its timeout.

The response is `{id, exit_code, message?, window?, tree?, png_base64?}`, keys in snake case. `window` is the [capture area](macui.md#commands)'s frame in screen points, clamped to the main screen: the driver captures only the main display, and a window with less than half of itself on it is refused with 65 (`The XCTest driver captures only the main display; move the window there or use driver macui`).

`exit_code` is what `macui` would exit with:

| Code | Meaning |
| --- | --- |
| 0 | Success |
| 64 | A command the driver does not serve |
| 65 | Invalid input, no or several matching elements, a resize that fell short |
| 77 | Refused: the identity, point or banner check |
| 70 | Any other failure of the driver; an error that is not a `macui` error is 70 with its description as the message |

## Commands

The driver serves these `macui` commands. Everything else, `launch`, `terminate`, `permissions` and the rest, is 64.

| Command | What the driver does |
| --- | --- |
| `capture` | Answers with the capture area's frame and a PNG of it, cut out of `XCUIScreen.main.screenshot()`, at the screen's pixel density. It is a crop of the screen, so a window or a banner in front of the app shows in it. The `--output` option is ignored: `mac-run` writes the PNG itself |
| `tree` | The snapshot of the app (`XCUIApplication.snapshot()`) in `macui`'s node shape (see Tree), cut at `--max-depth`, with the capture area's frame; popovers (`app.popovers`) that the snapshot does not hold are added as further roots |
| `press` | Finds the element in the snapshot (exactly one match, else 65) and clicks its centre with a real mouse click, after the point checks |
| `click` | Clicks the window point with a real mouse click, after the point checks |
| `type` | `typeText` with the text of `--text-file`. The app must have the focus |
| `key` | `typeKey` with the key and its modifiers |
| `scroll` | A scroll-wheel gesture at the point, by 50 points of content per `amount`. Without a point, at the middle of the area's main window (the point is checked as for a click) |
| `menu` | Clicks the menu bar items in turn. An item that does not appear within 2 s is 65 |
| `resize` | Drags the window's corner; see Resize |

The `drag` request is served too; see Drag.

## Identity, point and banner checks

Before every command the driver checks that the process with the pid in the request is the app: the same identity rule as `macui` (`TargetGuard`), on the pid, the bundle identifier and the real path of the app. A process that exited, or whose pid was reused, is refused (77).

Before a click (`click`, `press`, `scroll`, each drag of `resize`, and both ends of a `drag`) it checks the screen point:

- The app must have a window on screen: otherwise 77 `<bundle id> has no window on screen`.
- The first normal, visible (alpha above 0) window under the point must be the app's (a live app's windows are on the window list but invisible and take no clicks): otherwise 77 `Point (x, y) lands on Finder's window, not on a window of <app>`. This is the window part of `macui`'s point check (`TargetGuard`, read from the window list). There is no counterpart of `macui`'s accessibility hit test.
- No notification banner may be over the point: otherwise 77 `Point (x, y) is under a notification banner`. Banners are not windows of their own, so their frames come from the accessibility snapshot of Notification Center (`NotificationOverlay`). When that snapshot cannot be read the point is refused.

A refusal never clicks. The checks come in `macui`'s order: input, identity, the window part of the point check, the action.

## Drag

The `drag` request does a click-then-drag with the coordinates of the two ends:

```swift
start.click(forDuration: 0.5, thenDragTo: end, withVelocity: XCUIGestureVelocity(100), thenHoldForDuration: holdSeconds)
```

- `press(forDuration:thenDragTo:)` is not used: on the real Mac it never started an AppKit drag session, whatever the velocity or hold, while this gesture started one and delivered the drop for SwiftUI `.onDrag` with any provider and for `NSDraggingSource` (`beginDraggingSession`). Modifiers have not been proven on the Mac yet.
- An element end is resolved as for `press`: exactly one match in the snapshot (else 65), its centre. A window point is turned into a screen point as for `click`.
- Before anything moves, both ends pass the point checks above (identity, window, banner), and then these, in the order of the list. The first refusal is 77 and nothing moves, so a drag cannot end on another app:
  - **Windows over the end.** An end under a visible window (layer 0 or above, alpha above 0) of another app is refused: `Point (x, y) is under <owner>'s window`. That covers the Dock, the menu bar, status items and floating panels. The windows are read front to back; a window of the app ends the search, since what lies behind it is not under the pointer. Two kinds of windows are skipped: Notification Center's own, because it always has a full-screen one (its banners have the banner check), and those of the `AutomationModeUI` process, the Automation Mode overlay that is on screen all through an XCUITest session and takes no clicks. The overlay is recognised by its owner name.
  - **Screen edge.** An end within 8 points of an edge of the screen that holds it is refused: `Point (x, y) is too close to the screen edge`, because an auto-hidden Dock or a full-screen menu bar appears when the pointer reaches the edge.
  - **Path.** The straight path is sampled every 20 points, and each sample gets the windows rule (no edge rule), so the pointer never passes over another app's window, which could spring-load or take a drop. A refusal starts with `path: `.
  - **Time.** The drag takes the 0.5 s press, plus the distance at 100 points per second, plus the hold. Over 20 s is 65: `Drag too long: N s; the most is 20 s (distance/100 points per second plus hold)`.
  - A refusal of an end starts with `source: ` or `target: `, and names the drag's own options (`--from-id`, `--to-id`) where it names options.
- Right before the gesture the window's frame is read again, and the checks of both ends run again on the screen points taken earlier. A window that moved or was resized, or an end that now fails, is 77 and nothing has moved. The coordinates of the gesture are built after that.
- Modifiers are held by `XCUIElement.perform(withKeyModifiers:block:)`, built from the same flags as `key`.
- A failed XCUI gesture is recorded by XCTest as a test failure while the driver answers 0 (a known limitation).

## Resize

`resize` drags the bottom right corner (2 points inside it) of the main window of the capture area, found again by its window id after each drag, with a slow velocity, which is the only drag that resizes the window. (`macui` resizes the app's focused or main accessibility window instead, which can differ with several windows.) A drag lands a few points off and may stop short, when the size is beyond the screen or below the window's minimum. The driver therefore repeats the drag from the size it reached, at most 3 times, and stops as soon as the window is within 10 points of the requested width and height (`WindowResize.toleranceInPoints`). Within the tolerance is success.

- A drag ends inside the main screen (the one with the menu bar), so a size beyond the screen never aims the drag past its edge.
- A drag that changes neither the width nor the height by more than the tolerance ends the repetition at once.
- Each drag takes at most 11 seconds: a 1 second hold, then at most `WindowResize.longestDragSeconds` (10) of dragging, which raises the velocity above its 100 points per second minimum for long distances. The three drags stay under the 60 second reply timeout of `mac-run`.

Otherwise the call is 65 with a message naming both sizes:

`The window reached 1440x900, not the requested 1900x1000; the screen edge or the app's size limits stop it`

The window stays at the size it reached.

## Tree

The node is `macui`'s: `role`, `identifier`, `label`, `value`, `frame` (screen points), `enabled` and `children`.

- The role is the `AX` role name that `macui` gives the same kind of element: for example `button` becomes `AXButton`, `staticText` `AXStaticText`, `textField`, `searchField` and `secureTextField` `AXTextField`, `window`, `dialog` and `alert` `AXWindow`, `group` and `other` `AXGroup`. A type without a counterpart is `AXUnknown`. The whole table is `ElementRoles.swift`.
- The label is the element's description, else its title, else, for static text only, its value (SwiftUI `Text` exposes its string only as the value). An empty text is no text.
- The frame is the element's frame from the snapshot. `mac-run` converts frames to screenshot pixels.

## Stop

The driver stops when `<dir>/stop` exists, when `<dir>` is gone (the session's folder was deleted) or after `MACNODE_XCDRIVER_MAX_SECONDS`. `mac-run` creates `stop` at teardown. A runner whose `mac-run` died therefore ends by itself once the folder is deleted or the time is up.

The session keeps serving after XCUITest records a failure (`continueAfterFailure` is true), so one failed action does not end the session.
