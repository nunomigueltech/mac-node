# Private macOS parts

Live apps and `hidden-ui` copies load a harness (`Sources/Inject`, `Sources/InjectBoot`) into the app. It uses parts of macOS that Apple does not document and can change or remove in any update. This file lists them, says what breaks, and how to find a replacement.

Written on **macOS 27.2.1 (26B131)**, Xcode 27.2.

**Never weaken a safety check to make a new macOS pass.** A block that no longer reaches its method must stop the copy. Find the new method or class and block that.

## How you notice

- `mac-test doctor`, check `macos-proofs`: the macOS that runs, and the last one all proofs passed on.
- The start reply of a session, or the warnings of a `hidden-ui` job, carry a note after a macOS change.
- Proofs run once for each harness build and macOS build; the block proof runs at every start.

Where to look:

| Log | Holds | Kept |
|---|---|---|
| `<root>/sessions/<id>/log.txt` | Which proofs ran, and the last harness lines of one that failed | After the session, 14 days |
| The job's log (`mac-test job`) | The same for a `hidden-ui` job | With the job |
| `harness.log` and `proof-guard.log`, `proof-block.log`, `proof-menu.log` in the session's internal folder | Every harness line | Only while the session runs: look before you end it |

| Proof | When it fails |
|---|---|
| `guard` (watchdog) | No copy starts: `The harness watchdog did not end a visible window`. |
| `block` | No copy starts: `No copy started, because the harness is not proven to hide this build: <problem>`. |
| `keyboard` | Only for a session that asks for keyboard navigation: its start, or its `app_launch`, fails with `Keyboard navigation could not be turned on in this live app: ...`. Other sessions run as before. |
| `menu` | Copies start and draw stand-ins. Every session start says which parts failed. A later harness build or macOS build tries again. |

A menu proof counts as failed only when it began to present its test menu and did not pass, or a part is missing. One that could not run (the app had no window, out of memory, it ended before it presented) is not recorded: that start draws stand-ins and says so, and the next start tries again. Until a menu proof has passed, the watchdog and block proofs run without the menu hooks; after a pass the block proof runs again with them.

A copy that the harness ends has this exit status:

| Exit | Meaning |
|---|---|
| 91 | A crash (`GUARD FIRED crash signal=...`) |
| 92 | Out of memory |
| 93 | A proof did not pass |
| 94 | `FATAL`: a part that keeps the copy safe is missing |
| 95 | `FIRED no-crash-handler` or `no-thread` |
| 96, 97, 98 | `FIRED`: the copy came to the front, showed a visible window, or could not read the window list |
| 99 | `FIRED time-limit` |

The **small red square** that may flash at the bottom left of the Mac's screen is the watchdog proof: it shows one window past the block on purpose and checks that the guard ends the process. It comes once after each macOS update and after each new harness build (a mac-node upgrade), and is expected.

## Parts

"Stops" means the copy ends at its start and the line starting `FATAL` or `FIRED` is in the harness log.

### Keeping the copy invisible (`Safety.swift`, `FullScreen.swift`, `InjectBoot/guard.c`)

| Part | What it does | If it breaks | Fallback |
|---|---|---|---|
| `NSWindow` and subclass ordering methods and `setAlphaValue:`, found by scanning the class list | Public selectors, but the block relies on every window class reaching them | `FATAL block incomplete on NSWindow`, or the block proof names a window that reached the screen | None, stops |
| Window class names `_NSAlertPanel`, `NSSpellingPanel`, `SwiftUI.AppKitWindow`, `AppKitWindow`, `_NSPopoverWindow`, `SwiftUI.SheetWindow`, `SheetPresentationWindow`, `SwiftUI.SheetPresentationWindow` | The only windows that may be ordered in, transparent | A renamed class is refused (`window class=... NEVER ORDERED IN`): the alert, popover or sheet is missing from the picture | None |
| `GetFrontProcess`, `GetProcessPID` (`guard.c`, by `dlsym`) | The watchdog sees whether the copy came to the front | `GUARD start frontApi=0`; the front check is off | Window watch still runs |
| `_setNeedsZoom:` | The green button's action, which makes a Space on the desktop | `FATAL desktop changes not blocked` | None, stops |
| `_windowTilingMenu` | Adds the tiling items that AppKit puts in the Window menu only as it shows it | The items are missing from `menu-list` | None |
| `NSThemeFrame` `_isResizable`, `_contentLayoutRect`, `_didChangeContentLayoutRect`; key `titlebarContainerView` | Imitated full screen | `FATAL AppKit's frame view has no title bar or resize methods to replace` | None, stops |

### Keeping the copy away from the desktop and other processes (`Safety.swift`, `Spelling.swift`, `Dragging.swift`, `PanelStandIn.swift`)

| Part | What it does | If it breaks | Fallback |
|---|---|---|---|
| Menu actions `_rvMenuItemAction`, `_searchWithGoogleFromMenu:`, `_performStandardShareMenuItem:`, `_handleInsertFromContactsCommand:`, `_handleInsertFromPasswordsCommand:`, `_handleInsertFromCreditCardsCommand:` | Refused menu items, told by their action | The item is offered as available and may act on the desktop | None |
| `_learn:`, `_define:`, `_learnOrForgetOrInvalidate:word:dictionary:language:ephemeral:` | Keep the user's dictionary unchanged | `FATAL shared spelling not blocked` | None, stops |
| `_changeLanguage:` on `NSSpellChecker`; the items' `[language, vendor]` represented objects | Spelling language changes only in the copy | `FATAL` at start, or `BLOCKED _changeLanguage:` when a language is chosen | None |
| `beginDragging`, `_beginDragging`, `dragImage`, ..., `_beginWindowDrag`, `_startWindowDrag`, `_windowDragRecognized`, `_resizeWithEvent` on `NSView`, `NSWindow`, `NSCoreDragManager`, `NSDragManager` and others, by name prefix | Stop every system drag and window drag | `FATAL drag entry points not replaced`; a new name is not blocked and the drag reaches the desktop | None |
| `_resizeDirectionForMouseLocation:`, `_shouldStartWindowDragForEvent:` | Where a drag resizes or moves the window | A resize drag does nothing, or `A live app cannot tell on this macOS whether this drag moves the window` | Error for that drag |
| `_securityScopedURL`, `_securityScopedURLs` on `NSSavePanel` | The panel stand-ins' answers to SwiftUI | SwiftUI's file import or export gets no URL | None; `missing NSSavePanel ...` in the log |

### Mac Catalyst apps (`UIKitApp.swift`, `UIKitElements.swift`, `UIKitExits.swift`, `InjectBoot/automation.c`)

A live app built from iOS code is a Mac Catalyst app. The harness is macOS code and asks UIKit by name.

| Part | What it does | If it breaks | Fallback |
|---|---|---|---|
| Window class `UINSWindow`, ordered in transparent | The app's own windows | `window class=... NEVER ORDERED IN`, and the block proof fails | None, stops |
| `hostWindowForUIWindow:` on the application delegate, `attachedWindow` on its answer | Ties a UIKit window to the Mac window that shows it | A sheet or a second window is missing from the picture or the tree | None |
| `drawViewHierarchyInRect:afterScreenUpdates:` and `UIGraphicsPushContext` (public, but called from macOS code) | Draw the window: Core Animation's renderer leaves it empty | An empty window in the picture | Core Animation's renderer |
| `_AXSAutomationEnabled` and `_AXSApplicationAccessibilityEnabled` in `libAccessibility`, interposed | SwiftUI builds the elements of a scroll view's content only for an automation client | The harness does not link, or `ui_tree` lacks what scroll views hold | None |
| `sizeRestrictions` of `UIWindowScene` and the notification `UISceneWillConnectNotification` (public, but asked by name from macOS code) | Hold every scene at a phone's size | The session does not start: `did not get the phone's size` | None |
| `adjustedContentInset` of `UIScrollView` (public, asked by name) | Tells where bars lie over a scroll view, so a click is not given to a covered element | Clicks on rows under a bar are refused or lost | The hit test alone |
| `automationElements` (public), listed beside `accessibilityElements` and subviews | The walk of the elements | Elements are missing from `ui_tree` | None |
| `UIViewController` `presentViewController:animated:completion:` (public), filtered by the screen's class; `UIApplication` `openURL:`; `UIPrintInteractionController`; `UITextChecker` `learnWord:` (all public, replaced) | Keep the copy from opening links, the share sheet, document and photo pickers, Look Up and printing, and from teaching the dictionary | `FATAL UIKit ways out not blocked`. A screen of another class is not caught: the window block covers only what would be a window of this process | None, stops |
| Menu actions `_translate:`, `_lookup:`, `_share:` | Refused menu items, told by their action | The item is offered as available | None |

`UIPasteboard` reads the same board as `NSPasteboard`, which the harness replaces, so it needs no block of its own.

### Light and dark (`SystemAppearance.swift`)

| Part | What it does | If it breaks | Fallback |
|---|---|---|---|
| `+[NSAppearance _setSystemAppearanceTestingOverride:]` (1 light, 2 dark) | The look that one copy sees as the system's, for `set_appearance` | `This macOS cannot set the look of a live app: NSAppearance has no ...` | None; the rest of the session works |

### Keyboard navigation (`InjectBoot/keyboard_navigation.c`, `KeyboardProof.swift`)

| Part | What it does | If it breaks | Fallback |
|---|---|---|---|
| `CFPreferencesCopyValue` (public), interposed for the key `AppleKeyboardUIMode`, answered 2. HIToolbox's `_IsFullTabbingEnabled` reads it once per process, for `-[NSApplication isFullKeyboardAccessEnabled]` and `-[NSWindow _allowsAnyValidResponder]` | Keyboard navigation on in one copy alone | `... AppKit does not report it as on` | None; sessions without the option run as before |
| SwiftUI's own reading of the setting (its path is not traced) | Tab reaches SwiftUI buttons | `... Tab did not reach a SwiftUI button` | The same |

Never call HIToolbox `_SetFullTabbingEnabled`: it writes the setting for the whole user. Swizzling `isFullKeyboardAccessEnabled` and the launch argument `-AppleKeyboardUIMode 2` change nothing.

### Menus (`Safety.swift`, `RealMenu.swift`)

| Part | What it does | If it breaks | Fallback |
|---|---|---|---|
| Every `NSMenu` method named `popUp...` or `_popUp...`, among them `_popUpMenuRelativeToRect:inView:width:flags:selectedItemIndexProvider:` (SwiftUI `Menu` and `Picker`) and `_popUpMenuWithEvent:forView:`; `NSPopUpButtonCell` `trackMouse:inRect:ofView:untilMouseUp:` | Hand the menu to the harness instead of showing it. The first is also asked again to draw it | A new way onto the screen is not caught: the menu's window is still never ordered in, but the menu does not open in the copy | None |
| `NSMenuTrackingSession` `startRunningMenuEventLoop:`, `startMonitoringEvents:`, `startGestureRecognizersAndEventMonitors:`, `_setupMenuTracking`, `sendBeginTrackingNotifications`, `sendEndTrackingNotifications`, `_startGestureRecognizers:`; `NSContextMenuTrackingSession` `startMonitoringEvents:`; `NSMenuBarTrackingSession` `_setupMenuTracking`, `sendBeginTrackingNotifications`, `sendEndTrackingNotifications` | Made to do nothing, so presenting a menu starts no event loop, monitor or focus change. A subclass that implements one of them again counts as a missing part | `menus are drawn by the harness, missing [...]`; `The menu check failed, so menus are stand-ins` | Stand-in |
| `NSWindow` `_reallyDoOrderWindow:` | The path by which menu windows reach the window server | Same | Stand-in |
| Classes `NSPopupMenuWindow`, `_NSGlassEffectWindow` | The windows that are drawn | `no window for menu level 0: 0 popup windows` | Stand-in |
| `associatedImpl`, `highlightItemAtIndex:`, `openSubmenuFromHighlightedItem`, `unhighlightItemIfNeeded` | Highlight and open submenus as the harness's state says | `missing <name>` | Stand-in |
| `NSMenuItemView` `menuItem` | Finds the highlighted row, so that a menu taller than the picture keeps it in view | The picture of a tall menu shows its first rows | First rows |

### The cursor and hover (`Cursor.swift`)

| Part | What it does | If it breaks | Fallback |
|---|---|---|---|
| `+[NSCursor _isHidden]` | SwiftUI calls no hover handler for a pointer coming into a view while it is true, and macOS answers for the whole Mac; the copy answers for its own cursor | `hover may go unheard` in the log; `onHover` is not called while any process hides the Mac's cursor | None; the rest works |
| `_NSTrackingAreaAKManager` `_routeEnterExitEvent:` | AppKit routes the window server's enter and exit events through it, also those of the Mac's real pointer over a hidden window; all are dropped, and the harness's own go straight to an area's owner | `the real pointer may show as hover` in the log; a view under the Mac's pointer looks hovered and SwiftUI may miss the copy's first hover there | None; the rest works |
| `NSWindow` `_setCursorForMouseLocation:`, `_shouldShowCursorRects`, `_shouldResetCursorRects`; `+[NSCursor _setOverrideCursor:type:]`, `+[NSCursor _clearOverrideCursorAndSetArrow]`; `_NSTrackingAreaAKManager` `cursorUpdate:`, `routeEnterExitEvent:` | Which cursor the app asks for under its pointer | `cursor off` in the log; pictures show no cursor | None; the rest works |

### Drawing the picture (`Renderer.swift`)

| Part | What it does | If it breaks | Fallback |
|---|---|---|---|
| Ivar `_auxiliaryStorage`, `cgsWindow`, `contentContext`, its key `layer` | Lend the window's layer tree to Core Animation's renderer and give it back | `renderer threw ...`, a blank or missing window | `cacheDisplay` draws the views, without materials |
| `CARenderer` (public, but composing a window's own tree is not documented) | Draws windows, menus and popovers | As above | As above |

### Input and elements (`Pointing.swift`, `RowMenus.swift`, `VirtualMouse.swift`, `Server.swift`)

| Part | What it does | If it breaks | Fallback |
|---|---|---|---|
| Class names containing `HostingView`, starting `CellHostingView` | SwiftUI hover, and a right-click on a row that cannot be selected | No hover effect; the row's menu does not open | None |
| `NSEvent` `trackingArea` (public), replaced | Hover events of the virtual pointer | `missing ...`; no hover | None |
| `ToolTip`, `Popover` in window class names | Leave tooltips out of the picture; draw what lies under a popover | A tooltip in the picture; a popover without its backdrop | None |

### The accessibility audit (`AuditEngine.swift`, `AccessibilityAudit.swift`)

| Part | What it does | If it breaks | Fallback |
|---|---|---|---|
| `AccessibilityAudit.framework`; classes `AXAuditPluginManager`, `AXAuditer`, `AXAuditAutomationSupport`, `AXFScreenCaptureManager`, `AXFUIElement`, `AXAuditCategoryGeneral` and their methods; constants `AXFScreenCaptureImageDataKey`, `AXFScreenCaptureDisplayNativeScaleKey` | Runs Apple's audit on the copy | `audit` is an error naming the class, method or constant | None; `audit` fails, everything else works |
| `AXFObserverManagerIPC` `addObserver:selector:name:element:application:queue:` (in the private `AccessibilityFoundation`), made to do nothing | The audit registers no accessibility observer in the copy. HIServices reads an observer's notification list without a lock when a view of another process joins the app, which crashed copies (`SIGBUS` in `processObserverForRemoteProcessNotifications`) | `audit` is an error naming the class or method, also when the method takes other types. If macOS registers observers by another way, the crash can come back, and nothing says so | None; `audit` fails, everything else works |
| Keys `auditElement`, `elementRect`, `auditTestType` | Read an issue | Same | Same |
| Behaviour of `AXAuditContrastDetectionManager` `_topColorsForImageData:optimized:` (seen on macOS 27.2.1, 26B131): for a picture less than 5 pixels high its step, `round(height / 10)`, is 0 and its loop never ends, taking about 1 GB a second | The harness gives the engine no lower picture: it adds the rows next to the place | If a new macOS loops on higher pictures too, an audit ends the copy over its [memory limit](mac-run.md#live-sessions) (exit 92) | None; raise `ContrastCheck.minimumPictureHeight` |

## Finding a replacement

On the Mac (development mode, see the README):

1. Read the harness log for the `FATAL`, `missing` or `menu` line, and the crash line `GUARD FIRED crash signal=...`.
2. Dump the classes and methods with a small Objective-C program: `objc_copyClassList` for names, `class_copyMethodList` with `method_getTypeEncoding` for a class's methods. Compare with what this file expects.
3. For a crash or a hang, start the copy under `lldb` or `sample` it, and read the stack of the main thread.
4. Change the code, run the proofs again (delete the markers under `<root>/live` of your development root), and look at the picture.

To rehearse a failure of the menu proof, set `MACNODE_DEV_MENU_FAULT=missing` or `hang` when you start a session of a debug `mac-run` with `MACNODE_DEV_ROOT`, after deleting `menu-proof-*` there. Release builds ignore it.

For menus: the first trial built a menu window by hand, which stayed 16 by 10 points with no rows. Only AppKit's own presentation fills it, so the tracking session must be made inert, not skipped. `attachPopUp(withFrame:in:)` ordered no window and left later presentations without windows, so a pop-up button's menu is asked for with `popUp(positioning:at:in:)`. The index provider of `_popUpMenuRelativeToRect:...` is a block (`@?`) and is copied, because the menu is asked for again later.

## A macOS upgrade

1. Before: `mac-test drain`. After: `mac-test drain --resume`, then `mac-test doctor`.
2. Start a live app. Its start reply names the change. A red square may flash on the Mac's screen.
3. Open a menu (right-click the text) and look at one picture of it. It must look like the Mac's own menu.
4. A failed proof: read the message, find the part in the tables above, and follow "Finding a replacement".
5. Update the macOS version at the top of this file.
6. When you use a new private part, add a row here.
