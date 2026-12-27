import assert from "node:assert/strict";
import { test } from "node:test";
import { InternalError } from "../src/core/errors.ts";
import { createMacRunClient } from "../src/core/mac-run.ts";

function createRecordingClient(stdout: string) {
  const calls: { words: readonly string[]; timeoutMs: number }[] = [];
  const client = createMacRunClient(async (words, timeoutMs) => {
    calls.push({ words, timeoutMs });
    return stdout;
  });
  return { client, calls };
}

test("submitPassesEveryOptionAsSeparateWords", async () => {
  const { client, calls } = createRecordingClient('{"job_id":"j","workspace_id":"w","state":"queued"}');

  const result = await client.submit({
    workspaceId: "1a2b3c4d5e6f7a8b",
    action: "test",
    platform: "ios-sim",
    kind: "ui",
    subdir: "App Dir",
    scheme: "My App",
    device: "iPhone 17",
    only: ["AppTests/Login", "AppTests/Logout/testOut()"],
    testTimeoutSeconds: 90,
  });

  assert.equal(result.state, "queued");
  assert.deepEqual(calls[0], {
    words: [
      "submit", "--workspace", "1a2b3c4d5e6f7a8b", "--action", "test", "--platform", "ios-sim",
      "--kind", "ui", "--subdir", "App Dir", "--scheme", "My App", "--device", "iPhone 17",
      "--only", "AppTests/Login", "--only", "AppTests/Logout/testOut()",
      "--test-timeout", "90",
    ],
    timeoutMs: 60_000,
  });
});

test("submitOmitsOptionsThatAreNotGiven", async () => {
  const { client, calls } = createRecordingClient("{}");

  await client.submit({ workspaceId: "1a2b3c4d5e6f7a8b", action: "build", platform: "macos" });

  assert.deepEqual(calls[0]?.words, [
    "submit", "--workspace", "1a2b3c4d5e6f7a8b", "--action", "build", "--platform", "macos",
  ]);
});

test("submitAddsCleanOnlyWhenItIsTrue", async () => {
  const { client, calls } = createRecordingClient("{}");
  const request = { workspaceId: "1a2b3c4d5e6f7a8b", action: "build", platform: "macos" } as const;

  await client.submit({ ...request, clean: true });
  await client.submit({ ...request, clean: false });

  assert.equal(calls[0]?.words.at(-1), "--clean");
  assert.equal(calls[1]?.words.includes("--clean"), false);
});

test("jobWaitsLongerThanTheServerWaits", async () => {
  const { client, calls } = createRecordingClient('{"job_id":"20260131-140309-a1b2c3","log":"x"}');

  const result = await client.job("20260131-140309-a1b2c3", { waitSeconds: 20, logOffset: 4096, maxLogBytes: 65536 });

  assert.equal(result.log, "x");
  assert.deepEqual(calls[0], {
    words: [
      "job", "20260131-140309-a1b2c3",
      "--wait-seconds", "20", "--log-offset", "4096", "--max-log-bytes", "65536",
    ],
    timeoutMs: 35_000,
  });
});

test("workspaceInitAddsBranchOnlyWhenGiven", async () => {
  const { client, calls } = createRecordingClient("{}");

  await client.workspaceInit({ sourcePath: "/home/a/app" });
  await client.workspaceInit({ sourcePath: "/home/a/app", branch: "main" });

  assert.deepEqual(calls.map((call) => call.words), [
    ["workspace-init", "--source-path", "/home/a/app"],
    ["workspace-init", "--source-path", "/home/a/app", "--branch", "main"],
  ]);
  assert.equal(calls[0]?.timeoutMs, 30_000);
});

test("resultsCancelAndStatusUseTheirTimeouts", async () => {
  const { client, calls } = createRecordingClient('{"sessions":[]}');

  await client.results("20260131-140309-a1b2c3");
  await client.cancel("20260131-140309-a1b2c3");
  await client.status();

  assert.deepEqual(calls, [
    { words: ["results", "20260131-140309-a1b2c3"], timeoutMs: 30_000 },
    { words: ["cancel", "20260131-140309-a1b2c3"], timeoutMs: 40_000 },
    { words: ["status"], timeoutMs: 20_000 },
  ]);
});

test("rejectsOutputThatIsNotAJsonObject", async () => {
  for (const stdout of ["usage: mac-run", "[1]", "null", ""]) {
    const { client } = createRecordingClient(stdout);
    await assert.rejects(client.status(), InternalError);
  }
});

test("sessionStartPassesTargetAppJobAndDeviceWhenGiven", async () => {
  const { client, calls } = createRecordingClient('{"session_id":"s","state":"starting","target":"ios"}');

  await client.sessionStart({ target: "ios", appJobId: "20260131-140309-a1b2c3", device: "iPhone 17" });
  await client.sessionStart({ target: "mac", appJobId: "20260131-140309-a1b2c3" });

  assert.deepEqual(calls, [
    {
      words: ["session-start", "--target", "ios", "--app-job", "20260131-140309-a1b2c3", "--device", "iPhone 17"],
      timeoutMs: 30_000,
    },
    { words: ["session-start", "--target", "mac", "--app-job", "20260131-140309-a1b2c3"], timeoutMs: 30_000 },
  ]);
});

test("sessionStartPassesTheDriverOnlyWhenGiven", async () => {
  const { client, calls } = createRecordingClient('{"session_id":"s","state":"starting","target":"mac"}');

  await client.sessionStart({ target: "mac", appJobId: "20260131-140309-a1b2c3", driver: "macui" });

  assert.deepEqual(calls, [
    { words: ["session-start", "--target", "mac", "--app-job", "20260131-140309-a1b2c3", "--driver", "macui"], timeoutMs: 30_000 },
  ]);
});

test("sessionStartSendsTheDesktopTargetAsMac", async () => {
  const { client, calls } = createRecordingClient('{"session_id":"s","state":"starting","target":"mac"}');

  const started = await client.sessionStart({ target: "desktop", appJobId: "20260131-140309-a1b2c3" });

  assert.deepEqual(calls[0]?.words, ["session-start", "--target", "mac", "--app-job", "20260131-140309-a1b2c3"]);
  assert.equal(started.target, "desktop");
});

test("reportsTheMacTargetAsDesktopForASessionAndInStatus", async () => {
  const { client } = createRecordingClient('{"session_id":"s","target":"mac","sessions":[{"target":"mac"},{"target":"live"}]}');

  assert.equal((await client.session("20260131-140309-a1b2c3", 0)).target, "desktop");
  assert.equal((await client.sessionEnd("20260131-140309-a1b2c3")).target, "desktop");
  assert.deepEqual((await client.status()).sessions.map((session) => session.target), ["desktop", "live"]);
});

test("sessionAndSessionEndUseTheirTimeouts", async () => {
  const { client, calls } = createRecordingClient("{}");

  await client.session("20260131-140309-a1b2c3", 10);
  await client.sessionEnd("20260131-140309-a1b2c3");

  assert.deepEqual(calls, [
    { words: ["session", "20260131-140309-a1b2c3", "--wait-seconds", "10"], timeoutMs: 25_000 },
    { words: ["session-end", "20260131-140309-a1b2c3"], timeoutMs: 40_000 },
  ]);
});

test("uiPassesGivenOptionsAndRepeatsListOptions", async () => {
  const { client, calls } = createRecordingClient('{"session_id":"s","action":"key"}');

  await client.ui("key", "20260131-140309-a1b2c3", { key: "a", modifiers: ["cmd", "shift"] });
  await client.ui("menu-select", "20260131-140309-a1b2c3", { items: ["File", "Open Recent"] });
  await client.ui("wait-for", "20260131-140309-a1b2c3", { label: "Done", timeoutSeconds: 5, gone: true });
  await client.ui("launch", "20260131-140309-a1b2c3", { args: ["-a", "--b"] });
  await client.ui("tap", "20260131-140309-a1b2c3", { x: 0, y: 12 });
  await client.ui("screenshot", "20260131-140309-a1b2c3");
  await client.ui("tap", "20260131-140309-a1b2c3", { id: "row", button: "right", count: 2 });
  await client.ui("hover", "20260131-140309-a1b2c3", { label: "Read" });
  await client.ui("menu-list", "20260131-140309-a1b2c3", { items: ["View"] });
  await client.ui("tap", "20260131-140309-a1b2c3", { id: "row", modifiers: ["shift"] });

  assert.deepEqual(calls.map((call) => call.words), [
    ["ui", "key", "--session", "20260131-140309-a1b2c3", "--key", "a", "--modifier", "cmd", "--modifier", "shift"],
    ["ui", "menu-select", "--session", "20260131-140309-a1b2c3", "--item", "File", "--item", "Open Recent"],
    ["ui", "wait-for", "--session", "20260131-140309-a1b2c3", "--label", "Done", "--timeout-seconds", "5", "--gone"],
    ["ui", "launch", "--session", "20260131-140309-a1b2c3", "--arg", "-a", "--arg", "--b"],
    ["ui", "tap", "--session", "20260131-140309-a1b2c3", "--x", "0", "--y", "12"],
    ["ui", "screenshot", "--session", "20260131-140309-a1b2c3"],
    ["ui", "tap", "--session", "20260131-140309-a1b2c3", "--id", "row", "--button", "right", "--count", "2"],
    ["ui", "hover", "--session", "20260131-140309-a1b2c3", "--label", "Read"],
    ["ui", "menu-list", "--session", "20260131-140309-a1b2c3", "--item", "View"],
    ["ui", "tap", "--session", "20260131-140309-a1b2c3", "--id", "row", "--modifier", "shift"],
  ]);
  assert.equal(calls[0]?.timeoutMs, 50_000);
});

test("uiGivesTheAuditAsLongAsItMayTake", async () => {
  const { client, calls } = createRecordingClient('{"session_id":"s","action":"audit","findings":[],"skipped":[]}');

  await client.ui("audit", "20260131-140309-a1b2c3");

  assert.deepEqual(calls[0]?.words, ["ui", "audit", "--session", "20260131-140309-a1b2c3"]);
  assert.equal(calls[0]?.timeoutMs, 90_000);
});

test("uiTurnsCamelCaseOptionsIntoKebabCaseFlags", async () => {
  const { client, calls } = createRecordingClient('{"session_id":"s","action":"swipe"}');

  await client.ui("swipe", "20260131-140309-a1b2c3", { fromX: 1, toX: 2, timeoutSeconds: 3, maxBytes: 4 });

  assert.deepEqual(calls[0]?.words, [
    "ui", "swipe", "--session", "20260131-140309-a1b2c3",
    "--from-x", "1", "--to-x", "2", "--timeout-seconds", "3", "--max-bytes", "4",
  ]);
});

test("gcBuildsFlagsAndRepeatsGoneWorkspaces", async () => {
  const { client, calls } = createRecordingClient("{}");

  await client.gc({ isDryRun: true, schedule: "weekly", goneWorkspaceIds: ["0123456789abcdef", "fedcba9876543210"] });
  await client.gc({ isDryRun: false, goneWorkspaceIds: [] });

  assert.deepEqual(calls.map((call) => call.words), [
    ["gc", "--dry-run", "--weekly", "--gone-workspace", "0123456789abcdef", "--gone-workspace", "fedcba9876543210"],
    ["gc"],
  ]);
  assert.equal(calls[0]?.timeoutMs, 600_000);
});

test("drainReapDoctorAndWorkspacesBuildTheirWords", async () => {
  const { client, calls } = createRecordingClient("{}");

  await client.workspaces();
  await client.drain({ isResume: false });
  await client.drain({ isResume: true });
  await client.reap();
  await client.doctor({ isInteractive: false });
  await client.doctor({ isInteractive: true });

  assert.deepEqual(calls.map((call) => call.words), [
    ["workspaces"], ["drain"], ["drain", "--resume"], ["reap"], ["doctor"], ["doctor", "--interactive"],
  ]);
});
