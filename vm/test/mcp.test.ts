import assert from "node:assert/strict";
import * as fs from "node:fs/promises";
import * as os from "node:os";
import * as path from "node:path";
import { after, before, describe, it } from "node:test";
import { Client } from "@modelcontextprotocol/client";
import { StdioClientTransport } from "@modelcontextprotocol/client/stdio";

const serverPath = path.resolve(import.meta.dirname, "../src/mcp/main.ts");
const jobJson = JSON.stringify({
  job_id: "20260101-000000-abcdef",
  state: "building",
  message: "Building",
  updated_at: "2026-01-01T00:00:00Z",
  log: "a\nb\n",
  log_offset: 4,
  log_truncated: false,
});
const jpegBase64 = Buffer.from([0xff, 0xd8, 0xff, 0xd9]).toString("base64");
const sessionId = "20260101-000000-abcdef";
const screenshotJson = JSON.stringify({
  session_id: sessionId,
  action: "screenshot",
  screenshot: { mime_type: "image/jpeg", data: jpegBase64, width: 402, height: 874, scale: 1, cursor: "iBeam" },
});
const workspacesJson = JSON.stringify({
  workspaces: [
    { workspace_id: "0123456789abcdef", source_path: "SOURCE_GONE", client: "agent", last_used_at: "2026-01-01T00:00:00Z" },
    { workspace_id: "fedcba9876543210", source_path: "SOURCE_KEPT", client: "agent", last_used_at: "2026-01-01T00:00:00Z" },
  ],
});
const gcJson = JSON.stringify({
  dry_run: true, schedule: "regular", free_bytes_before: 5, free_bytes_after: 9,
  actions: [{ rule: "gone-workspace", path: "workspaces/0123456789abcdef", bytes: 4, action: "delete", reason: "gone" }],
  reports: [],
});
const unreachableMessage = "ssh: connect to host 192.168.1.210 port 22: Network is unreachable";

let tempDir: string;
let modeFile: string;
let sshCallsFile: string;
let sshWordsFile: string;
let client: Client;

/** The fake ssh behaves as the Mac according to the first word in the mode file. */
const fakeSsh = (modePath: string, callsPath: string, wordsPath: string, sourceGone: string, sourceKept: string) => `#!/bin/sh
echo call >> '${callsPath}'
echo "$*" >> '${wordsPath}'
case "$(cat '${modePath}')" in
  unreachable) echo '${unreachableMessage}' >&2; exit 255 ;;
  job) printf '%s\n' '${jobJson}' ;;
  screenshot) printf '%s\n' '${screenshotJson}' ;;
  gc) case "$*" in
    *workspaces*) printf '%s\n' '${workspacesJson}' | sed -e 's|SOURCE_GONE|${sourceGone}|' -e 's|SOURCE_KEPT|${sourceKept}|' ;;
    *) printf '%s\n' '${gcJson}' ;;
  esac ;;
esac
`;

async function setMacMode(mode: "unreachable" | "job" | "screenshot" | "gc"): Promise<void> {
  await fs.writeFile(modeFile, mode);
}

async function callTool(name: string, args: Record<string, unknown>) {
  const response = await client.callTool({ name, arguments: args });
  return {
    isError: response.isError === true,
    output: response.structuredContent as Record<string, unknown>,
    content: response.content as { type: string; data?: string; mimeType?: string; text?: string }[],
  };
}

before(async () => {
  tempDir = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), "mcp-test-")));
  const binDir = path.join(tempDir, "bin");
  modeFile = path.join(tempDir, "mode");
  sshCallsFile = path.join(tempDir, "ssh-calls");
  await fs.mkdir(binDir);
  sshWordsFile = path.join(tempDir, "ssh-words");
  const projectsDir = path.join(tempDir, "home", "dev");
  await fs.mkdir(path.join(projectsDir, "kept"), { recursive: true });
  await fs.writeFile(
    path.join(binDir, "ssh"),
    fakeSsh(modeFile, sshCallsFile, sshWordsFile, path.join(projectsDir, "gone"), path.join(projectsDir, "kept")),
    { mode: 0o755 },
  );
  await setMacMode("unreachable");

  const env = {
    PATH: `${binDir}${path.delimiter}${process.env.PATH}`,
    HOME: path.join(tempDir, "home"),
  };
  client = new Client({ name: "mcp-test", version: "0.0.0" });
  await client.connect(new StdioClientTransport({ command: process.execPath, args: [serverPath], env }));
});

after(async () => {
  await client.close();
  await fs.rm(tempDir, { recursive: true, force: true });
});

describe("mac-node-mcp server", () => {
  it("lists the eight job and cleanup tools and the twenty-four UI tools", async () => {
    const { tools } = await client.listTools();

    assert.deepEqual(tools.map((tool) => tool.name).sort(), [
      "app_launch", "app_reset", "app_terminate", "audit", "click", "device", "drag", "grant_permission", "hover", "logs",
      "mac_build", "mac_cancel", "mac_gc", "mac_job", "mac_results", "mac_status", "mac_test", "mac_wait",
      "menu_list", "menu_select", "open_url", "press_key", "push_notification", "screenshot", "scroll", "set_appearance",
      "set_location", "swipe", "tap", "type_text", "ui_session_end", "ui_session_start", "ui_tree",
      "wait_for", "window_resize",
    ]);
  });

  it("returnsAScreenshotAsImageContentWithoutBase64InTheText", async () => {
    await setMacMode("screenshot");

    const { isError, output, content } = await callTool("screenshot", { session_id: sessionId });

    assert.equal(isError, false);
    assert.equal(content[0]?.type, "text");
    assert.equal(content[0]?.text?.includes(jpegBase64), false);
    assert.deepEqual(content[1], { type: "image", data: jpegBase64, mimeType: "image/jpeg" });
    assert.deepEqual(output.screenshot, { mime_type: "image/jpeg", width: 402, height: 874, scale: 1, cursor: "iBeam" });
    assert.equal(output.session_id, sessionId);
  });

  it("rejectsTwoTargetsAsInvalidInputWithoutCallingTheMac", async () => {
    await fs.writeFile(sshCallsFile, "");

    const { isError, output } = await callTool("tap", { session_id: sessionId, id: "ok", label: "OK" });

    assert.equal(isError, true);
    assert.equal(output.error, "invalid_input");
    assert.equal(await fs.readFile(sshCallsFile, "utf8"), "");
  });

  it("turnsADragIntoTheDragActionWithItsSourceTargetModifiersAndHold", async () => {
    await setMacMode("screenshot");
    await fs.writeFile(sshWordsFile, "");

    const { isError } = await callTool("drag", {
      session_id: sessionId, from_id: "dragSource", to_x: 30, to_y: 40, modifiers: ["option"], hold_seconds: 1.5,
    });

    assert.equal(isError, false);
    assert.match(
      await fs.readFile(sshWordsFile, "utf8"),
      /'drag' '--session' '\d{8}-\d{6}-[0-9a-f]{6}' '--from-id' 'dragSource' '--to-x' '30' '--to-y' '40' '--modifier' 'option' '--hold-seconds' '1.5'/,
    );
  });

  it("rejectsADragWithoutATargetOrWithAHoldOutsideZeroToFiveWithoutCallingTheMac", async () => {
    await fs.writeFile(sshCallsFile, "");

    const withoutTarget = await callTool("drag", { session_id: sessionId, from_id: "a" });
    const holdTooLong = await callTool("drag", { session_id: sessionId, from_id: "a", to_id: "b", hold_seconds: 6 });

    assert.equal(withoutTarget.isError, true);
    assert.equal(withoutTarget.output.error, "invalid_input");
    assert.equal(holdTooLong.isError, true);
    assert.equal(await fs.readFile(sshCallsFile, "utf8"), "");
  });

  it("doesNotRetryUiSessionStartWhenTheMacIsUnreachable", async () => {
    await setMacMode("unreachable");
    await fs.writeFile(sshCallsFile, "");

    const { isError, output } = await callTool("ui_session_start", { target: "mac", app_job_id: "20260101-000000-123456" });

    assert.equal(isError, true);
    assert.equal(output.error, "mac_unreachable");
    assert.match(String(output.message), /a session may have started/);
    assert.equal((await fs.readFile(sshCallsFile, "utf8")).split("\n").filter(Boolean).length, 1);
  });

  for (const target of ["desktop", "mac"]) {
    it(`sendsTheUiSessionTarget_${target}_AsMac`, async () => {
      await setMacMode("unreachable");
      await fs.writeFile(sshWordsFile, "");

      await callTool("ui_session_start", { target, app_job_id: "20260101-000000-123456" });

      assert.match(await fs.readFile(sshWordsFile, "utf8"), /--target.*mac.*--app-job/);
    });
  }

  it("passesTheLiveTargetAndFixtureToTheMac", async () => {
    await setMacMode("unreachable");
    await fs.writeFile(sshWordsFile, "");

    await callTool("ui_session_start", { target: "live", app_job_id: "20260101-000000-123456", fixture: "two-books" });

    assert.match(await fs.readFile(sshWordsFile, "utf8"), /--target.*live.*--fixture.*two-books/);
  });

  it("passesKeyboardNavigationToTheMac", async () => {
    await setMacMode("unreachable");
    await fs.writeFile(sshWordsFile, "");

    await callTool("ui_session_start", { target: "live", app_job_id: "20260101-000000-123456", keyboard_navigation: true });

    assert.match(await fs.readFile(sshWordsFile, "utf8"), /--keyboard-navigation.*true/);
  });

  it("passesKeyboardNavigationOfALaunchToTheMac", async () => {
    await setMacMode("unreachable");
    await fs.writeFile(sshWordsFile, "");

    await callTool("app_launch", { session_id: "20260101-000000-123456", keyboard_navigation: true });

    assert.match(await fs.readFile(sshWordsFile, "utf8"), /launch.*--keyboard-navigation.*true/);
  });

  it("rejects a build outside the allowed folders", async () => {
    const { isError, output } = await callTool("mac_build", { path: "/etc", platform: "macos" });

    assert.equal(isError, true);
    assert.equal(output.error, "path_not_allowed");
  });

  it("rejectsATestTimeoutOutsideOneToSixHundredSeconds", async () => {
    for (const test_timeout_seconds of [0, 601, 1.5]) {
      const { isError } = await callTool("mac_test", { path: "/x", platform: "macos", kind: "ui", test_timeout_seconds });
      assert.equal(isError, true);
    }
  });

  it("rejectsACleanThatIsNotABooleanWithoutCallingTheMac", async () => {
    await fs.writeFile(sshCallsFile, "");

    const { isError } = await callTool("mac_build", { path: "/x", platform: "macos", clean: "yes" });

    assert.equal(isError, true);
    assert.equal(await fs.readFile(sshCallsFile, "utf8"), "");
  });

  it("reports an unreachable Mac in mac_status without an error", async () => {
    await setMacMode("unreachable");

    const { isError, output } = await callTool("mac_status", {});

    assert.equal(isError, false);
    assert.deepEqual(output, { reachable: false, reason: unreachableMessage });
  });

  it("returnsJobStateWithoutLogByDefaultAskingForOneLogByte", async () => {
    await setMacMode("job");
    await fs.writeFile(sshWordsFile, "");

    const polled = await callTool("mac_job", { job_id: "20260101-000000-abcdef", wait_seconds: 0 });

    assert.equal(polled.isError, false);
    assert.equal(polled.output.state, "building");
    assert.equal(polled.output.message, "Building");
    assert.equal(polled.output.updated_at, "2026-01-01T00:00:00Z");
    assert.equal("log" in polled.output, false);
    assert.equal("log_truncated" in polled.output, false);
    assert.match(await fs.readFile(sshWordsFile, "utf8"), /'--max-log-bytes' '1'/);
  });

  it("returnsTheLogSinceTheLastIncludeLogCallAndNotSinceAPollWithoutIt", async () => {
    await setMacMode("job");
    await fs.writeFile(sshWordsFile, "");
    const jobId = "20260101-000000-fedcba";

    await callTool("mac_job", { job_id: jobId, wait_seconds: 0 });
    const withLog = await callTool("mac_job", { job_id: jobId, wait_seconds: 0, include_log: true });
    await callTool("mac_job", { job_id: jobId, wait_seconds: 0 });
    await callTool("mac_job", { job_id: jobId, wait_seconds: 0, include_log: true });

    assert.equal(withLog.output.log, "a\nb\n");
    assert.equal(withLog.output.log_truncated, false);
    const offsets = (await fs.readFile(sshWordsFile, "utf8")).match(/'--log-offset' '\d+'/g);
    assert.deepEqual(offsets, ["'--log-offset' '0'", "'--log-offset' '0'", "'--log-offset' '4'", "'--log-offset' '4'"]);
  });

  it("returns unreachable_retrying with the last known state", async () => {
    await setMacMode("job");
    await callTool("mac_job", { job_id: "20260101-000000-abcdef", wait_seconds: 0 });

    await setMacMode("unreachable");
    const retrying = await callTool("mac_job", { job_id: "20260101-000000-abcdef", wait_seconds: 0 });

    assert.equal(retrying.isError, false);
    assert.equal(retrying.output.state, "unreachable_retrying");
    assert.equal(retrying.output.last_known_state, "building");
    assert.equal("log" in retrying.output, false);
  });

  it("runsMacGcAsADryRunByDefaultNamingTheGoneWorkspace", async () => {
    await setMacMode("gc");
    await fs.writeFile(sshWordsFile, "");

    const { isError, output } = await callTool("mac_gc", {});

    assert.equal(isError, false);
    assert.equal(output.dry_run, true);
    assert.deepEqual(output.gone_workspace_ids, ["0123456789abcdef"]);
    assert.deepEqual(output.warnings, []);
    assert.equal((output.actions as unknown[]).length, 1);
    const gcWords = (await fs.readFile(sshWordsFile, "utf8")).split("\n").find((line) => line.includes("'gc'"));
    assert.match(gcWords ?? "", /'gc' '--dry-run' '--gone-workspace' '0123456789abcdef'$/);
  });

  it("runsMacGcForRealWhenDryRunIsFalse", async () => {
    await setMacMode("gc");
    await fs.writeFile(sshWordsFile, "");

    await callTool("mac_gc", { dry_run: false });

    const gcWords = (await fs.readFile(sshWordsFile, "utf8")).split("\n").find((line) => line.includes("'gc'"));
    assert.match(gcWords ?? "", /'gc' '--gone-workspace' '0123456789abcdef'$/);
  });
});
