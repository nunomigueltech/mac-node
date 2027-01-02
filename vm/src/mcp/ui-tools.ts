import type { McpServer } from "@modelcontextprotocol/server";
import * as z from "zod";
import type { MacNode } from "../core/jobs.ts";
import type { UiAction, UiOptions, UiResult } from "../core/mac-run.ts";
import {
  callUi,
  endSession,
  requireDragOptions,
  requireSwipeOptions,
  requireTarget,
  startSession,
  type TargetInput,
} from "../core/sessions.ts";
import { respondTo, toolSuccess } from "./results.ts";

const sessionRules =
  "The session ends after 2 minutes without a call and always after 20 minutes (a live app: 15 minutes and 2 hours), so always call ui_session_end when you are done. Interactive sessions never count as passing tests: use mac_test for that. A call on a session that still waits in line fails with mac_busy naming its place, and keeps the place.";
const screenshotNote = "Returns a fresh screenshot of the app.";
const coordinateNote = "x and y are pixels of the latest screenshot.";
const keyboardNavigationNote =
  "Runs this copy with macOS's Keyboard navigation setting on, so that Tab and Shift-Tab also reach buttons and other controls; ui_tree marks the element with the focus (focused: true).";
const iosOnly = "iOS simulator sessions only.";
const macOnly = "macOS sessions only.";
const liveOnly = "Target live only.";
const liveSessionNotes =
  "A live app is a hidden copy of the macOS Debug app (Carrel Writer and its trial builds only); up to 8 run at once, also while others use the desktop. Its pictures show the mouse cursor in the shape the app asks for, and screenshot.cursor names it (an NSCursor name such as arrow, iBeam or pointingHand, or custom or hidden; absent until the pointer first moves and while it is outside every window): hover to check the cursor over a control. Use it to look at your work or try an interaction without waiting in the desktop's line. It starts with an empty store, or with the prepared data named by fixture. It has every tool except app_reset and the iOS ones; only there do tap and click also right-click, double-click and hold modifier keys, and press_key refuses cmd-control-d, cmd-control-space and cmd-shift-slash. A drag that the app turns into a drag and drop is delivered inside the copy; the call is refused when nothing at the target accepts it. A right-click and a click on a pop-up or pull-down button open a menu that is never put on screen: the picture shows it as macOS draws it, menu_list lists it, click with an item's label chooses it and escape closes it. The arrow keys, return and space work in an open menu. A drag from the title bar moves the copy's window and one from an edge of a resizable window resizes it. Alerts and confirmation dialogs are answered by clicking their buttons, and while one is open only it and the text-editing shortcuts act; open and save panels show as stand-ins that reach only the copy's own files. Enter Full Screen and Move & Resize change only the copy's window. Items that another process serves (Look Up, Translate, Share, Writing Tools, Speech and the like) are refused. window_resize is limited in height by the Mac's screen, not in width, and fails in full screen. It ends with app_exited when the app quits by itself or from its own Quit item; use app_terminate to quit it. With the job of a mac_build with platform mac-catalyst, a live app instead runs the app's iOS code on the Mac: a light copy, not an iPhone (iPad layout, mouse input, no phone keyboard or notch, menus drawn by the harness; pictures are labelled). It refuses drag, hover, audit, window_resize, arrow, page, home, end and forward-delete keys, Option and fn, Shift-Tab, keys and typing while no text field has the focus, and every way out of the app (links, sharing, pickers, printing, mail). Use it for layout, flows, typing and iOS-only logic; use Apple's simulator (target ios) for touch, keyboard, safe areas, the looks of sheets and menus, and as the final check.";

const keyNames = [
  "return", "escape", "tab", "space", "delete", "forward-delete", "up", "down", "left", "right", "home", "end",
  "page-up", "page-down", "equal", "minus", "comma", "period", "slash", "left-bracket", "right-bracket", "semicolon",
  "quote", "backslash", "grave",
  ..."abcdefghijklmnopqrstuvwxyz0123456789",
] as const;

const permissionServices = [
  "all", "calendar", "contacts-limited", "contacts", "location", "location-always", "photos-add", "photos",
  "media-library", "microphone", "motion", "reminders", "siri",
] as const;

const directionSchema = z.enum(["up", "down", "left", "right"]);
const pixel = () => z.number().int().min(0).max(10000);

const sessionShape = {
  session_id: z.string().describe("The session_id returned by ui_session_start."),
};

const targetShape = {
  id: z.string().optional().describe("Accessibility identifier of the element."),
  label: z.string().optional().describe("Exact accessibility label of the element."),
  x: pixel().optional().describe(`With y: a point. ${coordinateNote}`),
  y: pixel().optional().describe(`With x: a point. ${coordinateNote}`),
};
const targetNote = `Target: exactly one of id, label, or x and y together. ${coordinateNote}`;

/** What one tool call asks of `mac-run ui`. */
interface UiCall {
  action: UiAction;
  options: UiOptions;
}

/** Interaction results carry the screenshot as MCP image content; the JSON text and structuredContent omit the base64. */
function presentUiResult(output: { screenshot?: UiResult["screenshot"] }) {
  const { screenshot, ...rest } = output;
  if (screenshot === undefined) {
    return toolSuccess(output);
  }
  const { data, ...imageDetails } = screenshot;
  return toolSuccess({ ...rest, screenshot: imageDetails }, [{ type: "image", data, mimeType: "image/jpeg" }]);
}

export function registerUiTools(server: McpServer, node: MacNode): void {
  function addTool<Shape extends z.ZodRawShape>(
    name: string,
    description: string,
    shape: Shape,
    toCall: (input: z.infer<z.ZodObject<Shape>>) => UiCall,
  ): void {
    server.registerTool(
      name,
      { description, inputSchema: z.object({ ...sessionShape, ...shape }) as z.ZodObject },
      // The generic schema cannot be inferred through the spread, so the validated input is asserted here.
      respondTo(async (input: Record<string, unknown>) => {
        const { action, options } = toCall(input as z.infer<z.ZodObject<Shape>>);
        return callUi(node, input.session_id as string, action, options);
      }, presentUiResult),
    );
  }

  server.registerTool(
    "ui_session_start",
    {
      description: `Starts an interactive UI session with the app built by an earlier passing mac_build or mac_test job (app_job_id). Use target live for Carrel Writer (ready in seconds). Use the desktop only for what live cannot do, or for other apps. desktop: the app runs on the Mac's desktop, which everyone shares; ios: it runs on its own iOS simulator copy. Returns session_id with a first screenshot. If another job or session holds the Mac's desktop or simulator slots, the session waits in line (the same line as jobs, with a CI head start of 15 minutes) and the state is waiting: call mac_wait with the session_id, and again while the result has next; then call screenshot. If the state is still starting, call mac_wait with the session_id too, then screenshot. ${liveSessionNotes} ${sessionRules}`,
      inputSchema: z.object({
        target: z.enum(["live", "desktop", "ios", "mac"]).describe("live (first choice for Carrel Writer): a live app. desktop: the app runs on the Mac desktop (mac is an accepted alias). ios: an iOS simulator."),
        app_job_id: z.string().describe("The job_id of a finished mac_build or mac_test job for the same platform (macos for live and desktop, ios-sim for ios; live also takes a mac-catalyst build)."),
        device: z.string().optional().describe(`${iosOnly} Simulator model, e.g. "iPhone 17"; omit for the default.`),
        driver: z.enum(["xctest", "macui"]).optional().describe(`${macOnly} xctest (default) needs no privacy grants; macui needs macui's Accessibility and Screen Recording grants.`),
        fixture: z.string().optional().describe("Live app only. Name of the app's prepared data to start with; omit for an empty store."),
        keyboard_navigation: z.boolean().optional().describe(`Live Mac app only. ${keyboardNavigationNote} Default false.`),
      }),
    },
    respondTo(
      ({ target, app_job_id: appJobId, device, driver, fixture, keyboard_navigation: keyboardNavigation }) =>
        startSession(node, { target, appJobId, device, driver, fixture, keyboardNavigation }),
      presentUiResult,
    ),
  );

  server.registerTool(
    "ui_session_end",
    {
      description: "Ends an interactive UI session, closes the app and frees the Mac desktop or simulator. Call it as soon as you are done; ending an already ended session is fine.",
      inputSchema: z.object(sessionShape),
    },
    respondTo(({ session_id: sessionId }) => endSession(node, sessionId)),
  );

  addTool("app_launch", `Launches the app in the session (restarting it if it is running), keeping its data. In a live app the data is kept only if the app build supports --kept-store: the result says data kept or new, and arguments must be --name or --name=value (for example --appearance=dark) and are not remembered. ${screenshotNote} ${sessionRules}`,
    {
      arguments: z.array(z.string()).optional().describe("Launch arguments passed to the app."),
      keyboard_navigation: z.boolean().optional().describe(`Live Mac app only. ${keyboardNavigationNote} Omit to keep what the session has.`),
    },
    ({ arguments: args, keyboard_navigation: keyboardNavigation }) =>
      ({ action: "launch", options: { args, keyboardNavigation } }));

  addTool("app_terminate", `Quits the app in the session. ${screenshotNote} ${sessionRules}`,
    {}, () => ({ action: "terminate", options: {} }));

  addTool("app_reset", `Quits the app and launches it again with a fresh, empty home directory (on iOS, an erased simulator). On macOS this does not clear the container of a sandboxed app (~/Library/Containers/<bundle id>/Data), where such an app keeps its data; have the app clear its own data, for example on a launch argument. ${screenshotNote} ${sessionRules}`,
    {}, () => ({ action: "reset", options: {} }));

  addTool("screenshot", `Takes a screenshot of the app. Works on macOS and iOS sessions. ${sessionRules}`,
    {}, () => ({ action: "screenshot", options: {} }));

  addTool("ui_tree", `Returns the app's accessibility tree (role, identifier, label, value, frame; in a live app also focused: true on the element with the keyboard focus) as JSON, without a screenshot. Use identifiers and labels from it as targets. Works on macOS and iOS sessions. ${sessionRules}`,
    { max_depth: z.number().int().min(1).max(50).optional().describe("Limit the tree depth.") },
    ({ max_depth: maxDepth }) => ({ action: "tree", options: { maxDepth } }));

  addTool("logs", `Returns the app's own stdout/stderr and its os_log/Logger messages since your previous logs call; not system logs or crash reports. Works on macOS and iOS sessions, without a screenshot. ${sessionRules}`,
    { max_bytes: z.number().int().min(1).max(262144).optional().describe("At most this many bytes; default 65536.") },
    ({ max_bytes: maxBytes }) => ({ action: "logs", options: { maxBytes } }));

  const tapDescription = `Taps or clicks an element or point in the app. ${targetNote} button right, count 2 (double-click) and modifiers work with target live only. ${screenshotNote} Works on macOS and iOS sessions. ${sessionRules}`;
  const tapShape = {
    ...targetShape,
    button: z.enum(["left", "right"]).optional().describe(`${liveOnly} Mouse button; default left.`),
    count: z.number().int().min(1).max(2).optional().describe(`${liveOnly} 2 double-clicks; default 1.`),
    modifiers: z.array(z.enum(["cmd", "shift", "option", "control"])).optional()
      .describe(`${liveOnly} Keys held during a left click, e.g. shift to extend a selection.`),
  };
  type TapInput = TargetInput & Pick<UiOptions, "button" | "count" | "modifiers">;
  const toTap = ({ button, count, modifiers, ...target }: TapInput): UiCall => ({
    action: "tap",
    options: { ...requireTarget(target, { isRequired: true }), button, count, modifiers },
  });
  addTool("tap", tapDescription, tapShape, toTap);
  addTool("click", `Alias of tap. ${tapDescription}`, tapShape, toTap);

  addTool("hover", `Moves the pointer onto an element or point and leaves it there, so that hover effects show. ${targetNote} ${liveOnly} ${screenshotNote} ${sessionRules}`,
    targetShape,
    (input) => ({ action: "hover", options: requireTarget(input, { isRequired: true }) }));

  addTool("menu_list", `Lists menu items as JSON, without a screenshot: for each one title, enabled, checked, shortcut, has_submenu and available (false: a live app refuses it). With path, that menu of the menu bar, e.g. ["View"]; without it, the menu that is open now (context menu, pull-down or pop-up list), or the menu bar's titles when none is open. ${liveOnly} ${sessionRules}`,
    { path: z.array(z.string().min(1)).max(6).optional().describe("Menu bar path, outermost first.") },
    ({ path }) => ({ action: "menu-list", options: { items: path } }));

  addTool("audit", `Runs Apple's accessibility audit (contrast, element detection, hit region, element description, action, parent/child) on the live app as it is shown now, and returns JSON without a screenshot: findings, each with type, text, element (its identifier, when it has one) and frame (screenshot pixels), and skipped, what could not be checked. It can take up to 70 s; a call fails with the reason when the audit could not run, so an empty findings list means it ran and found nothing. Some findings are false positives of SwiftUI's own controls. ${liveOnly} ${sessionRules}`,
    {}, () => ({ action: "audit", options: {} }));

  addTool("type_text", `Types text into the focused field. One line only: use press_key with return for a new line. ${screenshotNote} Works on macOS and iOS sessions. ${sessionRules}`,
    { text: z.string().min(1).describe("The text to type.") },
    ({ text }) => ({ action: "type", options: { text } }));

  addTool("press_key", `Presses a key, optionally with modifiers (for example key "equal" with cmd presses ⌘=; punctuation keys are named equal, minus, comma, period, slash, left-bracket, right-bracket, semicolon, quote, backslash and grave). ${screenshotNote} Works on macOS and iOS sessions. ${sessionRules}`,
    {
      key: z.enum(keyNames),
      modifiers: z.array(z.enum(["cmd", "shift", "option", "control"])).optional(),
    },
    ({ key, modifiers }) => ({ action: "key", options: { key, modifiers } }));

  addTool("drag", `Drags with the mouse inside the app: presses at the source, moves to the target, rests there for hold_seconds, then releases, optionally holding modifier keys. It starts real AppKit drag sessions (SwiftUI onDrag/onDrop, NSDraggingSource), so use it for drag and drop, reordering, and dragging a selection. Source: exactly one of from_id, from_label, or from_x and from_y together. Target: exactly one of to_id, to_label, or to_x and to_y together. ${coordinateNote} Nothing moves, and the call is refused, when an end is off the app's window, under another app's window, the Dock, the menu bar or a notification banner, or within 8 points of the screen edge; when the straight path between the ends passes over another app's window; or when the drag would take over 20 s (0.5 s plus distance at 100 points per second plus hold_seconds). Pixel ends refer to the latest screenshot, which covers the main window and the popovers and sheets that meet it, so only an id or label end can reach a separate window of the app. ${macOnly} Needs the default xctest driver: a session started with driver macui refuses it. A live app drags too; there the refusals above do not apply, except that an end must be in the app's window and in view. ${screenshotNote} ${sessionRules}`,
    {
      from_id: z.string().optional().describe("Accessibility identifier of the element to press; its center is used."),
      from_label: z.string().optional().describe("Exact accessibility label of the element to press; its center is used."),
      from_x: pixel().optional().describe(`With from_y: the point to press. ${coordinateNote}`),
      from_y: pixel().optional().describe(`With from_x: the point to press. ${coordinateNote}`),
      to_id: z.string().optional().describe("Accessibility identifier of the element to drop on; its center is used."),
      to_label: z.string().optional().describe("Exact accessibility label of the element to drop on; its center is used."),
      to_x: pixel().optional().describe(`With to_y: the point to drop on. ${coordinateNote}`),
      to_y: pixel().optional().describe(`With to_x: the point to drop on. ${coordinateNote}`),
      modifiers: z.array(z.enum(["cmd", "shift", "option", "control"])).optional().describe("Keys held during the drag, e.g. option to copy."),
      hold_seconds: z.number().min(0).max(5).optional().describe("How long to rest on the target before releasing, so the target can react to the hover. Default 0.5."),
    },
    (input) => ({ action: "drag", options: requireDragOptions(input) }));

  addTool("scroll", `Scrolls the app's content. On macOS it scrolls over the point x, y (${coordinateNote}), or the middle of the window when you omit them (a live app fails when no scroll view there can move that way); on iOS it scrolls the whole screen and takes no point. ${screenshotNote} Works on macOS and iOS sessions. ${sessionRules}`,
    {
      direction: directionSchema,
      amount: z.number().int().min(1).max(20).optional().describe("Default 3."),
      x: targetShape.x,
      y: targetShape.y,
    },
    ({ direction, amount, x, y }) => ({
      action: "scroll",
      options: { direction, amount, ...requireTarget({ x, y }, { isRequired: false }) },
    }));

  addTool("swipe", `Swipes. Give a direction (an edge swipe), or from_x, from_y, to_x and to_y (${coordinateNote}). ${iosOnly} ${screenshotNote} ${sessionRules}`,
    {
      direction: directionSchema.optional(),
      from_x: pixel().optional(),
      from_y: pixel().optional(),
      to_x: pixel().optional(),
      to_y: pixel().optional(),
    },
    (input) => ({ action: "swipe", options: requireSwipeOptions(input) }));

  addTool("wait_for", `Waits until an element appears, or with gone until it disappears. ${targetNote} ${screenshotNote} Works on macOS and iOS sessions. ${sessionRules}`,
    {
      ...targetShape,
      timeout_seconds: z.number().int().min(1).max(30).optional().describe("Default 10."),
      gone: z.boolean().optional().describe("Wait for the element to disappear instead."),
    },
    ({ timeout_seconds: timeoutSeconds, gone, ...target }) => ({
      action: "wait-for",
      options: { timeoutSeconds, gone, ...requireTarget(target, { isRequired: true }) },
    }));

  addTool("menu_select", `Chooses a menu bar item, e.g. ["File", "Open Recent", "Clear Menu"]. ${macOnly} ${screenshotNote} ${sessionRules}`,
    { items: z.array(z.string().min(1)).min(1).max(6).describe("Menu path, outermost first.") },
    ({ items }) => ({ action: "menu-select", options: { items } }));

  addTool("window_resize", `Resizes the app's window, in points. ${macOnly} ${screenshotNote} ${sessionRules}`,
    { width: z.number().int().min(200).max(4000), height: z.number().int().min(200).max(4000) },
    ({ width, height }) => ({ action: "window-resize", options: { width, height } }));

  addTool("open_url", `Opens a URL (a deep link or universal link) on the simulator. ${iosOnly} ${screenshotNote} ${sessionRules}`,
    { url: z.string().min(1).max(2048) },
    ({ url }) => ({ action: "open-url", options: { url } }));

  addTool("set_location", `Sets the simulator's GPS location. ${iosOnly} ${screenshotNote} ${sessionRules}`,
    { latitude: z.number().min(-90).max(90), longitude: z.number().min(-180).max(180) },
    ({ latitude, longitude }) => ({ action: "set-location", options: { latitude, longitude } }));

  addTool("push_notification", `Delivers a push notification payload (an APNs JSON object, at most 4096 bytes) to the app. ${iosOnly} ${screenshotNote} ${sessionRules}`,
    { payload: z.record(z.string(), z.unknown()).describe('e.g. {"aps": {"alert": "Hello"}}') },
    ({ payload }) => ({ action: "push", options: { payload: JSON.stringify(payload) } }));

  addTool("grant_permission", `Grants the app a privacy permission without a prompt. ${iosOnly} ${screenshotNote} ${sessionRules}`,
    { service: z.enum(permissionServices) },
    ({ service }) => ({ action: "grant", options: { service } }));

  addTool("device", `Presses a hardware button: home, lock or siri. ${iosOnly} ${screenshotNote} ${sessionRules}`,
    { action: z.enum(["home", "lock", "siri"]) },
    ({ action }) => ({ action: "device", options: { action } }));

  addTool("set_appearance", `Switches between light and dark appearance, on iOS and in a live app (target live). On iOS it sets the simulator. In a live app it sets the look that this one copy sees as the system's, until the session ends, also across app_launch; a look the app sets itself still wins. A desktop session does not take it: a macOS app there follows builder's system appearance, which mac-node does not change. ${screenshotNote} ${sessionRules}`,
    { mode: z.enum(["light", "dark"]) },
    ({ mode }) => ({ action: "appearance", options: { mode } }));
}
