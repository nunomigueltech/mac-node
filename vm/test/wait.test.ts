import assert from "node:assert/strict";
import * as fs from "node:fs/promises";
import * as os from "node:os";
import * as path from "node:path";
import { after, before, describe, it } from "node:test";
import { setTimeout as delay } from "node:timers/promises";
import { InvalidInputError, MacUnreachableError } from "../src/core/errors.ts";
import type { MacNode } from "../src/core/jobs.ts";
import type { MacRunClient } from "../src/core/mac-run.ts";
import { runProcess } from "../src/core/remote.ts";
import { fetchResultsWithin, waitForAny, waitLimitsFor } from "../src/core/wait.ts";

const firstId = "20260101-000000-000001";
const secondId = "20260101-000000-000002";
const stepMs = 240_000;
const never = new Promise<never>(() => {});

/** A clock that jumps to the next sleeper's time whenever nothing else is left to run. */
function createClock() {
  let nowMs = 0;
  const sleepers: { atMs: number; wake: () => void }[] = [];
  const wakeNext = () => {
    const next = sleepers.sort((a, b) => a.atMs - b.atMs).shift();
    if (next === undefined) return;
    nowMs = Math.max(nowMs, next.atMs);
    next.wake();
  };
  const sleep = (ms: number, signal?: AbortSignal) =>
    new Promise<void>((resolve) => {
      if (signal?.aborted) return resolve();
      const sleeper = { atMs: nowMs + ms, wake: resolve };
      sleepers.push(sleeper);
      signal?.addEventListener("abort", () => {
        const index = sleepers.indexOf(sleeper);
        if (index >= 0) sleepers.splice(index, 1);
        resolve();
      });
      setImmediate(wakeNext);
    });
  return { now: () => nowMs, sleep };
}

type Clock = ReturnType<typeof createClock>;

interface FakeMac {
  job?: (id: string, waitSeconds: number) => Promise<object>;
  session?: (id: string, waitSeconds: number) => Promise<object>;
}

function createFakeNode(createMac: (clock: Clock) => FakeMac) {
  const clock = createClock();
  const mac = createMac(clock);
  const calls: string[] = [];
  const unknownId = async () => {
    throw new InvalidInputError("unknown id");
  };
  const macRun = {
    job: (id: string, { waitSeconds }: { waitSeconds: number }) => {
      calls.push(`job ${id}`);
      return (mac.job ?? unknownId)(id, waitSeconds);
    },
    session: (id: string, waitSeconds: number) => {
      calls.push(`session ${id}`);
      return (mac.session ?? unknownId)(id, waitSeconds);
    },
    cancel: async () => {
      calls.push("cancel");
    },
  };
  const node = { macRun: macRun as unknown as MacRunClient, now: clock.now, sleep: clock.sleep } as MacNode;
  return { node, clock, calls };
}

/** A job that ends `endsAtMs` after the start; like mac-run, a poll returns when it ends or when its wait is over. */
function jobEndingAt(clock: Clock, id: string, endsAtMs: number) {
  return async (waitSeconds: number) => {
    await clock.sleep(Math.max(0, Math.min(waitSeconds * 1000, endsAtMs - clock.now())));
    const isOver = clock.now() >= endsAtMs;
    return { job_id: id, state: isOver ? "finished" : "testing", message: isOver ? "Tests passed" : "Testing" };
  };
}

function jobs(endsAtMsById: Record<string, number>) {
  return (clock: Clock): FakeMac => ({ job: (id, waitSeconds) => jobEndingAt(clock, id, endsAtMsById[id] ?? 0)(waitSeconds) });
}

const wait = (node: MacNode, ids: string[], signal = new AbortController().signal) => waitForAny(node, ids, { stepMs, signal });

const states = (items: { state: string }[]) => items.map((item) => item.state);

describe("waitForAny", () => {
  it("returnsAtOnceForAnEndedJob", async () => {
    const { node, clock } = createFakeNode(jobs({ [firstId]: 0 }));

    const [item] = await wait(node, [firstId]);

    assert.equal(item?.done, true);
    assert.equal(clock.now(), 0);
  });

  it("returnsWhenTheSecondOfTwoJobsEnds", async () => {
    const { node, clock } = createFakeNode(jobs({ [firstId]: 900_000, [secondId]: 50_000 }));

    const items = await wait(node, [firstId, secondId]);

    assert.deepEqual(states(items), ["testing", "finished"]);
    assert.equal(clock.now(), 50_000);
  });

  it("returnsOpenItemsWhenTheStepIsOver", async () => {
    const { node, clock } = createFakeNode(jobs({ [firstId]: 900_000 }));

    const [item] = await wait(node, [firstId]);

    assert.equal(item?.done, false);
    assert.equal(clock.now(), stepMs);
  });

  it("doesNotWaitForAnIdThatHasNotAnsweredOnceAnotherIsDone", async () => {
    const { node, clock } = createFakeNode((clock) => ({
      job: (id, waitSeconds) => (id === secondId ? never : jobEndingAt(clock, id, 0)(waitSeconds)),
    }));

    const items = await wait(node, [firstId, secondId]);

    assert.deepEqual(states(items), ["finished", "unknown"]);
    assert.equal(clock.now(), 0);
  });

  it("endsTheStepWithTheLastKnownStateWhenAPollHangs", async () => {
    let polls = 0;
    const { node, clock } = createFakeNode((clock) => ({
      job: (id, waitSeconds) => (polls++ === 0 ? jobEndingAt(clock, id, 900_000)(waitSeconds) : never),
    }));

    const [item] = await wait(node, [firstId]);

    assert.equal(item?.state, "testing");
    assert.equal(clock.now(), stepMs);
  });

  it("saysThatAStateIsTheLastKnownOneWhenTheMacWentAway", async () => {
    let polls = 0;
    const { node } = createFakeNode((clock) => ({
      job: async (id, waitSeconds) => {
        if (polls++ > 0) throw new MacUnreachableError("Network is unreachable");
        return jobEndingAt(clock, id, 900_000)(waitSeconds);
      },
    }));

    const [item] = await wait(node, [firstId]);

    assert.equal(item?.state, "testing");
    assert.equal(item?.message, "Mac unreachable (Network is unreachable), so this is the last known state. Testing");
  });

  it("marksAnIdThatOnlyFailedAsUnreachable", async () => {
    const { node } = createFakeNode((clock) => ({
      job: async (id, waitSeconds) => {
        if (id === secondId) throw new MacUnreachableError("Network is unreachable");
        return jobEndingAt(clock, id, 40_000)(waitSeconds);
      },
    }));

    const items = await wait(node, [firstId, secondId]);

    assert.deepEqual(states(items), ["finished", "unreachable_retrying"]);
  });

  it("dropsTheOutageNoteWhenTheMacComesBack", async () => {
    let polls = 0;
    const { node } = createFakeNode((clock) => ({
      job: async (id, waitSeconds) => {
        if (polls++ === 1) throw new MacUnreachableError("Network is unreachable");
        return jobEndingAt(clock, id, 100_000)(waitSeconds);
      },
    }));

    const [item] = await wait(node, [firstId]);

    assert.equal(item?.state, "finished");
    assert.equal(item?.message, "Tests passed");
  });

  it("returnsTheIdsAsUnreachableWhenTheMacNeverAnswersInTheStep", async () => {
    const { node, clock } = createFakeNode(() => ({
      job: async () => {
        throw new MacUnreachableError("Network is unreachable");
      },
    }));

    const [item] = await wait(node, [firstId]);

    assert.equal(item?.state, "unreachable_retrying");
    assert.equal(item?.done, false);
    assert.equal(clock.now(), stepMs);
  });

  for (const [state, done] of [["active", true], ["ended", true], ["waiting", false]] as const) {
    it(`reportsA${state}SessionAsDone${done}`, async () => {
      const { node } = createFakeNode((clock) => ({
        session: async (id, waitSeconds) => {
          await clock.sleep(waitSeconds * 1000);
          return { session_id: id, state, message: "Waiting for mac-desktop", target: "mac" };
        },
      }));

      const [item] = await wait(node, [firstId]);

      assert.equal(item?.kind, "session");
      assert.equal(item?.done, done);
    });
  }

  it("tellsAnEndedSessionsNote", async () => {
    const note = "Menus in hidden copies are drawn stand-ins.";
    const { node } = createFakeNode(() => ({
      session: async (id) => ({ session_id: id, state: "ended", message: "The app did not start", target: "live", note }),
    }));

    const [item] = await wait(node, [firstId]);

    assert.equal(item?.message, `The app did not start. ${note}`);
  });

  it("pollsAWaitingSessionAtMostEveryTenSeconds", async () => {
    const polls: { atMs: number; waitSeconds: number }[] = [];
    const { node } = createFakeNode((clock) => ({
      session: async (id, waitSeconds) => {
        polls.push({ atMs: clock.now(), waitSeconds });
        await clock.sleep(waitSeconds * 1000);
        return { session_id: id, state: "waiting", message: "Waiting for mac-desktop", target: "mac" };
      },
    }));

    await wait(node, [firstId]);

    assert.equal(Math.max(...polls.map((poll) => poll.waitSeconds)), 10);
    const gapsMs = polls.slice(1).map((poll, index) => poll.atMs - (polls[index]?.atMs ?? 0));
    assert.equal(Math.max(...gapsMs), 10_000);
  });

  it("rejectsAMalformedIdWithoutAskingTheMac", async () => {
    const { node, calls } = createFakeNode(() => ({}));

    await assert.rejects(wait(node, ["../x"]), /is not a job id or session id/);
    assert.deepEqual(calls, []);
  });

  it("rejectsAnIdThatIsNeitherAJobNorASession", async () => {
    const { node } = createFakeNode(() => ({}));

    await assert.rejects(wait(node, [firstId]), new RegExp(`"${firstId}" is neither a job nor a UI session`));
  });

  it("stopsPollingWhenAbortedDuringAPollAndCancelsNothing", async () => {
    const abort = new AbortController();
    let polls = 0;
    const { node, clock, calls } = createFakeNode((clock) => ({
      job: (id, waitSeconds) => {
        if (polls++ === 0) return jobEndingAt(clock, id, 900_000)(waitSeconds);
        abort.abort();
        return clock.sleep(waitSeconds * 1000).then(() => ({ job_id: id, state: "testing", message: "Testing" }));
      },
    }));

    await wait(node, [firstId], abort.signal);
    const callsAtReturn = calls.length;
    await delay(50);

    assert.equal(clock.now() < stepMs, true);
    assert.equal(calls.length, callsAtReturn);
    assert.equal(calls.includes("cancel"), false);
  });
});

describe("waitLimitsFor", () => {
  for (const [clientName, stepSeconds, resultsSeconds] of [
    ["claude-code", 240, 25],
    ["codex-mcp-client", 240, 25],
    ["paseo-opencode", 40, 12],
    [undefined, 40, 12],
  ] as const) {
    it(`gives${clientName}AStepOf${stepSeconds}Seconds`, () => {
      assert.deepEqual(waitLimitsFor(clientName), { stepMs: stepSeconds * 1000, resultsMs: resultsSeconds * 1000 });
    });
  }
});

describe("fetchResultsWithin", () => {
  let directory: string;
  let rsyncPidFile: string;

  before(async () => {
    directory = await fs.mkdtemp(path.join(os.tmpdir(), "wait-test-"));
    rsyncPidFile = path.join(directory, "rsync-pid");
    await fs.writeFile(path.join(directory, "rsync"), `#!/bin/sh\necho $$ > '${rsyncPidFile}'\nexec sleep 30\n`, { mode: 0o755 });
  });

  after(async () => {
    await fs.rm(directory, { recursive: true, force: true });
  });

  /** A node with a real clock whose download runs a real process that never ends. */
  function createNodeWithEndlessDownload(): MacNode {
    return {
      macRun: {
        results: async () => ({ workspace_id: "0123456789abcdef", state: "finished", results_directory: "r", summary: null }),
      } as unknown as MacRunClient,
      remoteShell: ["ssh"],
      resultsRoot: path.join(directory, "results"),
      runProcess: (argv, options) => runProcess([path.join(directory, "rsync"), ...argv.slice(1)], options),
      now: Date.now,
      sleep: (ms, signal) => delay(ms, undefined, { signal }).catch(() => {}),
      home: directory,
    };
  }

  async function isRsyncRunning(): Promise<boolean> {
    const pid = Number(await fs.readFile(rsyncPidFile, "utf8"));
    try {
      process.kill(pid, 0);
      return true;
    } catch {
      return false;
    }
  }

  async function fetchTimed(budgetMs: number, signal: AbortSignal, node = createNodeWithEndlessDownload()) {
    const startedMs = Date.now();
    const fetch = await fetchResultsWithin(node, firstId, { budgetMs, signal });
    return { fetch, tookMs: Date.now() - startedMs };
  }

  const notFetched = (seconds: number) => ({ pendingReason: `not fetched within ${seconds} s` });

  it("givesUpOnAResultsCallThatHangs", async () => {
    const node = createNodeWithEndlessDownload();
    node.macRun.results = () => never;

    const { fetch, tookMs } = await fetchTimed(500, new AbortController().signal, node);

    assert.deepEqual(fetch, notFetched(0.5));
    assert.equal(tookMs < 1_500, true, `took ${tookMs} ms`);
  });

  it("givesTheReasonWhenTheLocalResultsFolderCannotBeMade", async () => {
    const notAFolder = path.join(directory, "a-file");
    await fs.writeFile(notAFolder, "");
    const node = { ...createNodeWithEndlessDownload(), resultsRoot: notAFolder };

    const { fetch } = await fetchTimed(500, new AbortController().signal, node);

    assert.match("pendingReason" in fetch ? fetch.pendingReason : "", /ENOTDIR/);
  });

  it("givesUpAndKillsTheDownloadWhenTheBudgetEnds", async () => {
    const { fetch, tookMs } = await fetchTimed(500, new AbortController().signal);
    await delay(100);

    assert.equal("pendingReason" in fetch, true);
    assert.equal(tookMs < 1_500, true, `took ${tookMs} ms`);
    assert.equal(await isRsyncRunning(), false);
  });

  it("returnsAtOnceWhenAbortedAndTheDownloadStillEndsWithTheBudget", async () => {
    const abort = new AbortController();
    setTimeout(() => abort.abort(), 300);

    const { fetch, tookMs } = await fetchTimed(2_000, abort.signal);

    assert.equal("pendingReason" in fetch, true);
    assert.equal(tookMs < 1_000, true, `took ${tookMs} ms`);
    assert.equal(await isRsyncRunning(), true);
    await delay(2_000);
    assert.equal(await isRsyncRunning(), false);
  });
});
