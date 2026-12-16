import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import * as fs from "node:fs/promises";
import * as os from "node:os";
import * as path from "node:path";
import { after, before, describe, it } from "node:test";
import { promisify } from "node:util";
import { runCli } from "../src/cli/main.ts";
import { MacUnreachableError, WorkspaceBusyError } from "../src/core/errors.ts";
import type { MacNode } from "../src/core/jobs.ts";
import type { JobOutcome, JobState, MacRunClient, ResultsResult, StatusResult } from "../src/core/mac-run.ts";

const workspaceId = "0123456789abcdef";
const jobId = "20260101-000000-abcdef";
const noStatusJobs: StatusResult = { resources: [], jobs: [], sessions: [], disk_free_bytes: 0, xcode_version: null, wifi: null, memory_pressure: null };
const progressLine = /^\d\d:\d\d:\d\d (\w+): (.*)$/;

type MacRunMethod = keyof MacRunClient;
type Handlers = Partial<Record<MacRunMethod, (...args: any[]) => unknown>>;

let home: string;

before(async () => {
  home = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), "cli-test-")));
  await fs.mkdir(path.join(home, "dev", "app", ".git"), { recursive: true });
});

after(async () => {
  await fs.rm(home, { recursive: true, force: true });
});

function jobResult(state: JobState, message: string, outcome?: JobOutcome) {
  return { job_id: jobId, state, message, updated_at: "", outcome, log: "", log_offset: 0, log_truncated: false };
}

function resultsResult(outcome: JobOutcome, summary: ResultsResult["summary"] = null): ResultsResult {
  return { job_id: jobId, workspace_id: workspaceId, state: "finished", outcome, results_directory: "results", summary };
}

/** Answers each call with the next response (the last one repeats); an Error response is thrown. */
function inSequence(...responses: unknown[]) {
  let index = 0;
  return () => {
    const response = responses[Math.min(index++, responses.length - 1)];
    if (response instanceof Error) {
      throw response;
    }
    return response;
  };
}

function finishedJob(outcome: JobOutcome) {
  return jobResult("finished", "done", outcome);
}

/** Throws `error` for the first `times` calls, then answers like `inSequence(...responses)`. */
function failTimes(times: number, error: Error, ...responses: unknown[]) {
  return inSequence(...Array<unknown>(times).fill(error), ...responses);
}

function createFakeNode(handlers: Handlers): MacNode {
  let clock = 1_000_000;
  const defaults: Handlers = {
    workspaceInit: () => ({ workspace_id: workspaceId, src_path: `${workspaceId}/src/`, meta: {} }),
    status: () => noStatusJobs,
    submit: () => ({ job_id: jobId, workspace_id: workspaceId, state: "queued" }),
    results: () => resultsResult("passed"),
  };
  const macRun = {} as Record<string, unknown>;
  for (const name of ["workspaceInit", "submit", "job", "results", "cancel", "status"] as const) {
    macRun[name] = async (...args: unknown[]) => (handlers[name] ?? defaults[name])?.(...args);
  }
  return {
    macRun: macRun as MacRunClient,
    remoteShell: ["ssh", "-T"],
    resultsRoot: path.join(home, "results"),
    runProcess: async () => ({ exitCode: 0, signal: null, stdout: "", stderr: "", timedOut: false }),
    now: () => clock,
    sleep: async (ms) => {
      clock += ms;
    },
    home,
  };
}

async function run(args: string[], handlers: Handlers = {}, interrupted?: AbortSignal) {
  const out: string[] = [];
  const err: string[] = [];
  const exitCode = await runCli(args, {
    node: createFakeNode(handlers),
    out: (line) => out.push(line),
    err: (line) => err.push(line),
    interrupted,
  });
  return { exitCode, out, err };
}

const appPath = () => path.join(home, "dev", "app");
const buildArgs = () => ["build", appPath(), "--platform", "macos"];
const testArgs = () => ["test", appPath(), "--kind", "unit", "--platform", "ios-sim", "--only", "A/B"];

describe("usage errors", () => {
  const badInvocations: Record<string, string[]> = {
    noCommand: [],
    unknownCommand: ["deploy"],
    unknownOption: ["build", "/x", "--platform", "macos", "--verbose"],
    missingOptionValue: ["build", "/x", "--platform"],
    badPlatform: ["build", "/x", "--platform", "windows"],
    missingKind: ["test", "/x", "--platform", "macos"],
    badKind: ["test", "/x", "--platform", "macos", "--kind", "some"],
    missingPath: ["build", "--platform", "macos"],
    kindOnBuild: ["build", "/x", "--platform", "macos", "--kind", "unit"],
    argumentsOnStatus: ["status", "now"],
  };
  for (const [name, args] of Object.entries(badInvocations)) {
    it(`exits64WithUsageOn_${name}`, async () => {
      const { exitCode, err } = await run(args);
      assert.equal(exitCode, 64);
      assert.ok(err.some((line) => line.startsWith("Usage:")));
    });
  }

  it("printsUsageAndExits0OnHelp", async () => {
    const { exitCode, out } = await run(["--help"]);
    assert.equal(exitCode, 0);
    assert.match(out.join("\n"), /mac-test build/);
  });
});

describe("start errors", () => {
  it("exits65ForAPathOutsideTheAllowlist", async () => {
    const { exitCode, err } = await run(["build", "/etc", "--platform", "macos"]);
    assert.equal(exitCode, 65);
    assert.equal(err.length, 1);
  });

  it("exits3WhenTheWorkspaceIsBusy", async () => {
    const busy = new WorkspaceBusyError(jobId, `Job ${jobId} is still running`);
    const { exitCode, err } = await run(buildArgs(), { submit: () => { throw busy; }, status: () => ({ ...noStatusJobs, jobs: [{ job_id: jobId, workspace_id: workspaceId, state: "building" }] }) });
    assert.equal(exitCode, 3);
    assert.match(err.join("\n"), new RegExp(jobId));
  });
});

describe("running a job", () => {
  const outcomes: Array<[JobOutcome, number]> = [
    ["passed", 0], ["tests_failed", 1], ["build_failed", 2], ["lock_timeout", 3], ["cancelled", 5], ["error", 70],
  ];
  for (const [outcome, exitCode] of outcomes) {
    it(`exits${exitCode}AndEndsWithTheOutcomeLineFor_${outcome}`, async () => {
      const result = await run(buildArgs(), { job: inSequence(finishedJob(outcome)), results: () => resultsResult(outcome) });
      assert.equal(result.exitCode, exitCode);
      assert.equal(result.out.at(-1), `${outcome} (exit ${exitCode})`);
      assert.ok(result.out.includes(`Job ${jobId} queued (workspace ${workspaceId})`));
    });
  }

  it("printsCountsFailuresBuildErrorsLogExcerptAndResultsDirectory", async () => {
    const summary = {
      counts: { total: 10, passed: 8, failed: 1, skipped: 1, expected_failures: 0 },
      failures: [
        { test: "testLogin", target: "AppTests", message: "boom", file: "A.swift", line: 12 },
        { test: "testBare", message: "no location" },
      ],
      build_errors: [{ message: "bad type", file: "B.swift", line: 3 }, { message: "linker failed" }],
      log_excerpt: ["excerpt one"],
      failure_screenshots: [],
    };
    const { out } = await run(testArgs(), { job: inSequence(finishedJob("tests_failed")), results: () => resultsResult("tests_failed", summary) });
    assert.ok(out.includes("Tests: 8 passed, 1 failed, 1 skipped of 10"));
    assert.ok(out.includes("FAIL AppTests/testLogin A.swift:12: boom"));
    assert.ok(out.includes("FAIL testBare: no location"));
    assert.ok(out.includes("ERROR B.swift:3: bad type"));
    assert.ok(out.includes("ERROR linker failed"));
    assert.ok(out.includes("excerpt one"));
    assert.ok(out.includes(`Results: ${path.join(home, "results", workspaceId, jobId)}`));
  });

  it("omitsTheLogExcerptWhenTheJobPassed", async () => {
    const summary = { failures: [], build_errors: [], log_excerpt: ["noise"], failure_screenshots: [] };
    const { out } = await run(buildArgs(), { job: inSequence(finishedJob("passed")), results: () => resultsResult("passed", summary) });
    assert.ok(!out.includes("noise"));
  });

  it("printsOneProgressLinePerStateOrMessageChange", async () => {
    const { out } = await run(buildArgs(), {
      job: inSequence(
        jobResult("queued", "Queued"),
        jobResult("queued", "Queued"),
        jobResult("waiting_for_lock", "Waiting for mac-desktop"),
        jobResult("waiting_for_lock", "Waiting for mac-desktop"),
        jobResult("building", "Building"),
        finishedJob("passed"),
      ),
    });
    const progress = out.map((line) => progressLine.exec(line)).filter((match) => match !== null).map((match) => `${match[1]}: ${match[2]}`);
    assert.deepEqual(progress, ["queued: Queued", "waiting_for_lock: Waiting for mac-desktop", "building: Building", "finished: done"]);
  });

  it("printsTheUnreachableLineOnceThenReachableAgainAndFinishes", async () => {
    // The first poll retries internally for 45 s (six attempts) before the CLI sees the error.
    const { exitCode, out, err } = await run(buildArgs(), {
      job: failTimes(12, new MacUnreachableError("Network is unreachable"), jobResult("building", "Building"), finishedJob("tests_failed")),
      results: () => resultsResult("tests_failed"),
    });
    const unreachableLines = err.filter((line) => /^Mac unreachable since \d\d:\d\d:\d\d \(Network is unreachable\), retrying; the job keeps running on the Mac$/.test(line));
    assert.equal(unreachableLines.length, 1);
    assert.equal(out.filter((line) => line === "Mac reachable again").length, 1);
    assert.equal(exitCode, 1);
  });

  it("exits4NamingTheJobWhenUnreachableForOverTenMinutes", async () => {
    const { exitCode, err } = await run(buildArgs(), { job: () => { throw new MacUnreachableError("Network is unreachable"); } });
    assert.equal(exitCode, 4);
    assert.equal(err.at(-1), `Gave up after 10 minutes. Job ${jobId} keeps running on the Mac; check it with mac-test status.`);
  });

  it("cancelsTheJobAndExits130OnInterrupt", async () => {
    const interruption = new AbortController();
    const { exitCode, out } = await run(buildArgs(), {
      job: () => {
        interruption.abort();
        return new Promise(() => {});
      },
      cancel: () => ({ job_id: jobId, state: "cancelled", outcome: "cancelled" }),
    }, interruption.signal);
    assert.equal(exitCode, 130);
    assert.ok(out.includes(`Cancelling job ${jobId}…`));
    assert.ok(out.includes(`Job ${jobId} is cancelled (cancelled)`));
  });

  it("cancelsAJobSubmittedAfterAnInterruptDuringStart", async () => {
    const interruption = new AbortController();
    interruption.abort();
    const { exitCode, out } = await run(buildArgs(), {
      cancel: () => ({ job_id: jobId, state: "cancelled", outcome: "cancelled" }),
    }, interruption.signal);
    assert.equal(exitCode, 130);
    assert.ok(out.includes(`Cancelling job ${jobId}…`));
  });
});

describe("status", () => {
  it("summarisesResourcesQueueDiskXcodeAndWifi", async () => {
    const status: StatusResult = {
      resources: [
        { name: "build", holder: null },
        { name: "mac-desktop", holder: { job_id: jobId, client: "agent", since: "2026-01-01T14:02:00Z" } },
      ],
      jobs: [{ job_id: "20260101-000001-abcdef", state: "waiting_for_lock", message: "Waiting for mac-desktop" }] as StatusResult["jobs"],
      sessions: [],
      disk_free_bytes: 123_400_000_000,
      xcode_version: "26.1",
      wifi: { rssi_dbm: -25, noise_dbm: -90, transmit_rate_mbps: 2401 },
      memory_pressure: "normal",
    };
    const { exitCode, out } = await run(["status"], { status: () => status });
    assert.equal(exitCode, 0);
    assert.equal(out[0], "build: free");
    assert.match(out[1] ?? "", new RegExp(`^mac-desktop: agent job ${jobId} since \\d\\d:\\d\\d$`));
    assert.ok(out.includes("Queue: 1 job"));
    assert.ok(out.includes("  20260101-000001-abcdef waiting_for_lock: Waiting for mac-desktop"));
    assert.ok(out.includes("Disk free: 123.4 GB"));
    assert.ok(out.includes("Xcode: 26.1"));
    assert.ok(out.includes("Wi-Fi: RSSI -25 dBm, 2401 Mbit/s"));
    assert.ok(out.includes("Memory pressure: normal"));
  });

  it("rendersASessionHolderAndListsActiveSessions", async () => {
    const sessionId = "20260101-140200-abcdef";
    const status: StatusResult = {
      ...noStatusJobs,
      resources: [{ name: "mac-desktop", holder: { session_id: sessionId, client: "agent", since: "2026-01-01T14:02:00Z" } }],
      sessions: [{ session_id: sessionId, target: "mac", state: "active", message: "Running" }] as StatusResult["sessions"],
    };
    const { out } = await run(["status"], { status: () => status });
    assert.match(out[0] ?? "", new RegExp(`^mac-desktop: agent session ${sessionId} since \\d\\d:\\d\\d$`));
    assert.ok(out.includes("Sessions: 1"));
    assert.ok(out.includes(`  ${sessionId} mac active: Running`));
  });

  it("reportsUnreadableMemoryPressureAsUnknown", async () => {
    const { out } = await run(["status"]);
    assert.ok(out.includes("Memory pressure: unknown"));
  });

  it("reportsNoWifiAsNotConnected", async () => {
    const { out } = await run(["status"]);
    assert.ok(out.includes("Wi-Fi: not connected"));
  });

  it("exits4WhenTheMacIsUnreachable", async () => {
    const { exitCode, err } = await run(["status"], { status: () => { throw new MacUnreachableError("Network is unreachable"); } });
    assert.equal(exitCode, 4);
    assert.deepEqual(err, ["Mac unreachable (Network is unreachable)"]);
  });
});

describe("simulate-outage ssh", () => {
  const fakeSsh = path.join(import.meta.dirname, "..", "scripts", "simulate-outage", "ssh");
  const run_ = promisify(execFile);

  async function runFakeSsh(flagAgeSeconds: number | undefined, args: string[]) {
    const flag = path.join(home, `outage-${flagAgeSeconds}`);
    await fs.rm(flag, { force: true });
    if (flagAgeSeconds !== undefined) {
      await fs.writeFile(flag, "");
      const modified = new Date(Date.now() - flagAgeSeconds * 1000);
      await fs.utimes(flag, modified, modified);
    }
    return run_(fakeSsh, args, { env: { ...process.env, MAC_NODE_OUTAGE_FLAG: flag } }).then(
      ({ stdout, stderr }) => ({ code: 0, stdout, stderr }),
      (failure) => ({ code: failure.code as number, stdout: failure.stdout as string, stderr: failure.stderr as string }),
    );
  }

  it("failsLikeAnUnreachableNetworkWhileTheFlagIsFresh", async () => {
    const result = await runFakeSsh(0, ["-V"]);
    assert.equal(result.code, 255);
    assert.equal(result.stderr.trim(), "ssh: connect to host mac-builder port 22: Network is unreachable");
  });

  it("runsTheRealSshWhenTheFlagIsOlderThan30Seconds", async () => {
    const result = await runFakeSsh(60, ["-V"]);
    assert.equal(result.code, 0);
    assert.match(result.stderr + result.stdout, /OpenSSH/);
  });

  it("runsTheRealSshWhenThereIsNoFlag", async () => {
    const result = await runFakeSsh(undefined, ["-V"]);
    assert.equal(result.code, 0);
  });
});
