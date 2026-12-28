import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { InvalidInputError, MacUnreachableError } from "../src/core/errors.ts";
import { requireSessionId } from "../src/core/ids.ts";
import type { MacNode } from "../src/core/jobs.ts";
import { createMacRunClient } from "../src/core/mac-run.ts";
import { callUi, endSession, requireDragOptions, requireSwipeOptions, requireTarget, startSession } from "../src/core/sessions.ts";

const sessionId = "20260101-000000-abcdef";
const appJobId = "20260101-000000-123456";
const shot = { mime_type: "image/jpeg", data: "AAAA", width: 402, height: 874, scale: 1 };
const activeSession = { session_id: sessionId, state: "active", target: "ios", message: "Running", ends_at: "2026-01-01T00:20:00Z" };

type Reply = (words: readonly string[]) => unknown;

/** A node whose mac-run answers by `reply` (an Error is thrown), with a clock moved only by sleep and by `session` waits. */
function createFakeNode(reply: Reply) {
  const calls: (readonly string[])[] = [];
  const sleeps: number[] = [];
  let clock = 1_000_000;
  const node = {
    macRun: createMacRunClient(async (words) => {
      calls.push(words);
      if (words[0] === "session") clock += Number(words[3] ?? 0) * 1000; // a real `session` call blocks for its wait
      const answer = reply(words);
      if (answer instanceof Error) throw answer;
      return JSON.stringify(answer);
    }),
    now: () => clock,
    sleep: async (ms: number) => {
      sleeps.push(ms);
      clock += ms;
    },
  } as unknown as MacNode;
  return { node, calls, sleeps };
}

function unreachable(): MacUnreachableError {
  return new MacUnreachableError("Network is unreachable");
}

describe("startSession", () => {
  it("startsPollsUntilActiveAndTakesAScreenshot", async () => {
    let polls = 0;
    const fake = createFakeNode(([subcommand]) => {
      if (subcommand === "session-start") return { session_id: sessionId, state: "starting", target: "ios" };
      if (subcommand === "session") return ++polls < 2 ? { ...activeSession, state: "starting", message: "Booting" } : activeSession;
      return { session_id: sessionId, action: "screenshot", screenshot: shot };
    });

    const started = await startSession(fake.node, { target: "ios", appJobId });

    assert.equal(started.state, "active");
    assert.deepEqual(started.screenshot, shot);
    assert.deepEqual(fake.calls.map((words) => words[0]), ["session-start", "session", "session", "ui"]);
  });

  it("tellsTheSessionsNoteWithItsStart", async () => {
    const note = "macOS changed from 27.2.1 (26B131) to 27.3.0 (26C50).";
    const fake = createFakeNode(([subcommand]) => {
      if (subcommand === "session-start") return { session_id: sessionId, state: "starting", target: "live" };
      if (subcommand === "session") return { ...activeSession, message: "Active", note };
      return { session_id: sessionId, action: "screenshot", screenshot: shot };
    });

    const started = await startSession(fake.node, { target: "live", appJobId });

    assert.equal(started.message, `Active. ${note}`);
  });

  it("keepsTheNoteWhenTheFirstScreenshotFails", async () => {
    const note = "macOS changed from 27.2.1 (26B131) to 27.3.0 (26C50).";
    const fake = createFakeNode(([subcommand]) => {
      if (subcommand === "session-start") return { session_id: sessionId, state: "starting", target: "live" };
      if (subcommand === "session") return { ...activeSession, message: "Active", note };
      return unreachable();
    });

    const started = await startSession(fake.node, { target: "live", appJobId });

    assert.ok(started.message.endsWith(note));
  });

  it("returnsAnEndedSessionWithoutAScreenshot", async () => {
    const fake = createFakeNode(([subcommand]) =>
      subcommand === "session-start"
        ? { session_id: sessionId, state: "starting", target: "mac" }
        : { ...activeSession, state: "ended", end_reason: "start_failed", message: "mac-desktop is held by ci job x" });

    const started = await startSession(fake.node, { target: "mac", appJobId });

    assert.equal(started.state, "ended");
    assert.equal(started.end_reason, "start_failed");
    assert.equal(started.screenshot, undefined);
    assert.equal(fake.calls.length, 2);
  });

  it("returnsAWaitingSessionWithItsPlaceAndHowToKeepIt", async () => {
    const place = "Waiting for mac-desktop: 2nd in line, behind ci job 20260101-000000-aaaaaa…";
    const fake = createFakeNode(([subcommand]) =>
      subcommand === "session-start"
        ? { session_id: sessionId, state: "starting", target: "mac" }
        : { ...activeSession, state: "waiting", message: place });

    const started = await startSession(fake.node, { target: "mac", appJobId });

    assert.equal(started.state, "waiting");
    assert.equal(started.screenshot, undefined);
    assert.ok(started.message.startsWith(`Session ${sessionId} is waiting in line: ${place} `));
    assert.ok(started.message.endsWith("To stay in line, call mac_wait with this session_id, and again while the result has next; then call screenshot. A session loses its place 120 s after the last poll."));
    assert.ok(fake.calls.every((words) => words[0] !== "ui"));
  });

  it("doesNotRetrySessionStartWhenTheMacIsUnreachable", async () => {
    const fake = createFakeNode(() => unreachable());

    await assert.rejects(startSession(fake.node, { target: "mac", appJobId }), (error: Error) => {
      assert.ok(error instanceof MacUnreachableError);
      assert.match(error.message, /a session may have started/);
      return true;
    });

    assert.equal(fake.calls.length, 1);
    assert.deepEqual(fake.sleeps, []);
  });

  it("reportsAStartedSessionWhenThePollEndsUnreachable", async () => {
    const fake = createFakeNode(([subcommand]) =>
      subcommand === "session-start" ? { session_id: sessionId, state: "starting", target: "mac" } : unreachable());

    const started = await startSession(fake.node, { target: "mac", appJobId });

    assert.equal(started.session_id, sessionId);
    assert.equal(started.state, "starting");
    assert.match(started.message, /was started and may be running/);
  });
});

describe("callUi", () => {
  it("doesNotRetryAnActionAndSaysItMayHaveHappened", async () => {
    const fake = createFakeNode(() => unreachable());

    await assert.rejects(callUi(fake.node, sessionId, "tap", { id: "ok" }), /the action may have happened/);

    assert.equal(fake.calls.length, 1);
  });

  it("retriesAReadWhileTheMacIsUnreachable", async () => {
    let attempts = 0;
    const fake = createFakeNode(() => (++attempts < 3 ? unreachable() : { session_id: sessionId, action: "screenshot" }));

    const result = await callUi(fake.node, sessionId, "screenshot", {});

    assert.equal(result.action, "screenshot");
    assert.deepEqual(fake.sleeps, [2000, 4000]);
  });

  it("rejectsAMalformedSessionIdBeforeCallingTheMac", async () => {
    const fake = createFakeNode(() => ({}));

    await assert.rejects(callUi(fake.node, "../x", "screenshot", {}), InvalidInputError);

    assert.equal(fake.calls.length, 0);
  });
});

describe("endSession", () => {
  it("retriesBecauseEndingTwiceIsHarmless", async () => {
    let attempts = 0;
    const fake = createFakeNode(() => (++attempts < 2 ? unreachable() : { ...activeSession, state: "ended" }));

    const ended = await endSession(fake.node, sessionId);

    assert.equal(ended.state, "ended");
    assert.equal(fake.calls.length, 2);
  });
});

describe("requireTarget", () => {
  it("acceptsExactlyOneOfIdLabelOrPoint", () => {
    assert.deepEqual(requireTarget({ id: "ok" }, { isRequired: true }), { id: "ok", label: undefined, x: undefined, y: undefined });
    assert.deepEqual(requireTarget({ x: 1, y: 2 }, { isRequired: true }).x, 1);
  });

  it("rejectsTwoTargetsNoTargetAndHalfAPoint", () => {
    for (const input of [{ id: "a", label: "b" }, { id: "a", x: 1, y: 2 }, {}, { x: 1 }]) {
      assert.throws(() => requireTarget(input, { isRequired: true }), InvalidInputError);
    }
  });

  it("allowsNoTargetWhenItIsOptional", () => {
    assert.deepEqual(requireTarget({}, { isRequired: false }), {});
    assert.throws(() => requireTarget({ id: "a", label: "b" }, { isRequired: false }), InvalidInputError);
  });
});

describe("requireDragOptions", () => {
  it("mapsEachEndToItsOwnOptionsAndPassesModifiersAndHold", () => {
    assert.deepEqual(
      requireDragOptions({ from_label: "Item", to_x: 5, to_y: 6, modifiers: ["cmd"], hold_seconds: 2 }),
      {
        fromId: undefined, fromLabel: "Item", fromX: undefined, fromY: undefined,
        toId: undefined, toLabel: undefined, toX: 5, toY: 6, modifiers: ["cmd"], holdSeconds: 2,
      },
    );
  });

  it("rejectsAMissingTwoOrHalfAnEndNamingTheEnd", () => {
    const inputs = [
      { to_id: "b" },
      { from_id: "a" },
      { from_id: "a", from_label: "A", to_id: "b" },
      { from_id: "a", to_id: "b", to_label: "B" },
      { from_x: 1, to_id: "b" },
      { from_id: "a", to_y: 2 },
    ];
    for (const input of inputs) {
      assert.throws(() => requireDragOptions(input), InvalidInputError);
    }
    assert.throws(() => requireDragOptions({ from_id: "a" }), /exactly one to: to_id, to_label/);
  });
});

describe("requireSwipeOptions", () => {
  it("acceptsADirectionOrAllFourCoordinates", () => {
    assert.deepEqual(requireSwipeOptions({ direction: "left" }), { direction: "left" });
    assert.deepEqual(requireSwipeOptions({ from_x: 1, from_y: 2, to_x: 3, to_y: 4 }), { fromX: 1, fromY: 2, toX: 3, toY: 4 });
  });

  it("rejectsNothingBothAndPartialCoordinates", () => {
    for (const input of [{}, { direction: "up", from_x: 1, from_y: 2, to_x: 3, to_y: 4 }, { from_x: 1, from_y: 2 }]) {
      assert.throws(() => requireSwipeOptions(input), InvalidInputError);
    }
  });
});

it("requireSessionIdUsesTheJobIdSyntax", () => {
  assert.equal(requireSessionId(sessionId), sessionId);
  assert.throws(() => requireSessionId("abc"), InvalidInputError);
});
