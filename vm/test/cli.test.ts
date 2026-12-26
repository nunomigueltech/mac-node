import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import * as fs from "node:fs/promises";
import * as os from "node:os";
import * as path from "node:path";
import { after, before, describe, it } from "node:test";
import { promisify } from "node:util";
import { runCli } from "../src/cli/main.ts";
import { MacBusyError, MacUnreachableError, WorkspaceBusyError } from "../src/core/errors.ts";
import type { MacNode } from "../src/core/jobs.ts";
import type { HostProbes } from "../src/core/maintenance.ts";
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

function resultsResult(outcome: JobOutcome, summary: ResultsResult["summary"] = null, message = "done"): ResultsResult {
  return { job_id: jobId, workspace_id: workspaceId, state: "finished", outcome, message, results_directory: "results", summary };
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
  for (const name of ["workspaceInit", "submit", "job", "results", "cancel", "status", "session", "workspaces", "gc", "drain", "reap", "doctor"] as const) {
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

const emptyHost: HostProbes = { env: {}, readTextFile: async () => undefined, statEntry: async () => undefined };

async function run(args: string[], handlers: Handlers = {}, interrupted?: AbortSignal, host = emptyHost) {
  const out: string[] = [];
  const err: string[] = [];
  const exitCode = await runCli(args, {
    node: createFakeNode(handlers),
    out: (line) => out.push(line),
    err: (line) => err.push(line),
    interrupted,
    host,
  });
  return { exitCode, out, err };
}

/** Runs `wait` against a Mac that holds every poll for the seconds asked and then gives the next response. */
async function runTimedWait(args: string[], ...responses: unknown[]) {
  const answer = inSequence(...responses);
  const askedWaitSeconds: number[] = [];
  const out: string[] = [];
  const err: string[] = [];
  const node: MacNode = createFakeNode({
    job: async (_jobId, { waitSeconds }) => {
      askedWaitSeconds.push(waitSeconds);
      await node.sleep(waitSeconds * 1000);
      return answer();
    },
  });
  const exitCode = await runCli(["wait", jobId, ...args], { node, out: (line) => out.push(line), err: (line) => err.push(line), host: emptyHost });
  return { exitCode, out, err, askedWaitSeconds };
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
    testTimeoutNotAnInteger: ["test", "/x", "--platform", "macos", "--kind", "ui", "--test-timeout", "1.5"],
    testTimeoutWithoutValue: ["test", "/x", "--platform", "macos", "--kind", "ui", "--test-timeout"],
    kindOnBuild: ["build", "/x", "--platform", "macos", "--kind", "unit"],
    argumentsOnStatus: ["status", "now"],
    gcNightlyAndWeekly: ["gc", "--nightly", "--weekly"],
    gcUnknownOption: ["gc", "--force"],
    drainWithArgument: ["drain", "now"],
    reapWithOption: ["reap", "--all"],
    doctorWithArgument: ["doctor", "everything"],
    waitWithoutId: ["wait"],
    waitTwoIds: ["wait", jobId, jobId],
    waitWithUnknownOption: ["wait", jobId, "--follow"],
    waitTimeoutZero: ["wait", jobId, "--timeout", "0"],
    waitTimeoutTooLong: ["wait", jobId, "--timeout", "7201"],
    waitTimeoutNotAnInteger: ["wait", jobId, "--timeout", "1.5"],
    waitTimeoutWithoutValue: ["wait", jobId, "--timeout"],
    waitSessionWithoutId: ["wait-session"],
    waitSessionTwoIds: ["wait-session", "20260101-000000-abcdef", "20260101-000000-abcdef"],
    waitSessionTimeoutZero: ["wait-session", "20260101-000000-abcdef", "--timeout", "0"],
    waitSessionTimeoutTooLong: ["wait-session", "20260101-000000-abcdef", "--timeout", "7201"],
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

describe("test timeout", () => {
  it("passesTheTimeoutToTheSubmittedJob", async () => {
    const submitted: unknown[] = [];
    const { exitCode } = await run([...testArgs(), "--test-timeout", "60"], {
      submit: (request) => { submitted.push(request); return { job_id: jobId, workspace_id: workspaceId, state: "queued" }; },
      job: inSequence(finishedJob("passed")),
    });
    assert.equal(exitCode, 0);
    assert.equal((submitted[0] as { testTimeoutSeconds?: number }).testTimeoutSeconds, 60);
  });
});

describe("clean", () => {
  it("passesCleanToBuildAndTestJobsOnlyWhenGiven", async () => {
    const submitted: { clean?: boolean }[] = [];
    const handlers = {
      submit: (request: { clean?: boolean }) => { submitted.push(request); return { job_id: jobId, workspace_id: workspaceId, state: "queued" }; },
      job: inSequence(finishedJob("passed"), finishedJob("passed"), finishedJob("passed")),
    };
    await run(["build", appPath(), "--platform", "macos", "--clean"], handlers);
    await run([...testArgs(), "--clean"], handlers);
    await run(testArgs(), handlers);

    assert.deepEqual(submitted.map((request) => request.clean === true), [true, true, false]);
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

  it("printsTheMessageOfAJobThatDidNotPass", async () => {
    const message = "A system dialog (UserNotificationCenter) is on builder's desktop; someone at the Mac must answer it.";
    const { out } = await run(testArgs(), { job: inSequence(finishedJob("error")), results: () => resultsResult("error", null, message) });
    assert.ok(out.includes(`Message: ${message}`));
  });

  it("printsNoMessageLineWhenAnOlderMacRunSendsNone", async () => {
    const { message: _omitted, ...withoutMessage } = resultsResult("error");
    const { out } = await run(testArgs(), { job: inSequence(finishedJob("error")), results: () => withoutMessage });
    assert.ok(!out.some((line) => line.startsWith("Message:")));
  });

  it("printsNoMessageForAPassedJob", async () => {
    const { out } = await run(buildArgs(), { job: inSequence(finishedJob("passed")), results: () => resultsResult("passed") });
    assert.ok(!out.some((line) => line.startsWith("Message:")));
  });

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

  it("countsIncompleteTestsApartFromPassedOnesAndNamesThem", async () => {
    const summary = {
      counts: { total: 3, passed: 2, failed: 0, skipped: 0, expected_failures: 0, incomplete: 1 },
      incomplete: [{ test: "AlphaUITests/testAudit", target: "AppUITests", reason: "accessibility audit not run" }],
      failures: [], build_errors: [], log_excerpt: [], failure_screenshots: [],
    };
    const args = ["test", appPath(), "--kind", "hidden-ui", "--platform", "macos"];
    const { out } = await run(args, { job: inSequence(finishedJob("passed")), results: () => resultsResult("passed", summary) });
    assert.ok(out.includes("Tests: 2 passed, 0 failed, 1 incomplete, 0 skipped of 3"));
    assert.ok(out.includes("INCOMPLETE AppUITests/AlphaUITests/testAudit: accessibility audit not run"));
  });

  it("printsTheSummaryWarnings", async () => {
    const summary = { failures: [], build_errors: [], log_excerpt: [], failure_screenshots: [], warnings: ["Windows left open by the tests: Finder +2"] };
    const { out } = await run(buildArgs(), { job: inSequence(finishedJob("passed")), results: () => resultsResult("passed", summary) });
    assert.ok(out.includes("WARNING Windows left open by the tests: Finder +2"));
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

describe("wait", () => {
  it("printsTheResultsOfAFinishedJobAndExitsWithItsCode", async () => {
    const summary = { failures: [], build_errors: [{ message: "bad type", file: "B.swift", line: 3 }], log_excerpt: [], failure_screenshots: [] };
    const { exitCode, out } = await run(["wait", jobId], {
      job: inSequence(jobResult("building", "Building"), finishedJob("build_failed")),
      results: () => resultsResult("build_failed", summary),
    });
    assert.equal(exitCode, 2);
    assert.ok(out.includes("ERROR B.swift:3: bad type"));
    assert.ok(out.includes(`Results: ${path.join(home, "results", workspaceId, jobId)}`));
    assert.equal(out.at(-1), "build_failed (exit 2)");
  });

  it("exits0ForAPassedJob", async () => {
    const { exitCode, out } = await run(["wait", jobId], { job: inSequence(finishedJob("passed")) });
    assert.equal(exitCode, 0);
    assert.equal(out.at(-1), "passed (exit 0)");
  });

  it("exits130OnInterruptWithoutCancellingTheJob", async () => {
    const interruption = new AbortController();
    let wasCancelled = false;
    const { exitCode } = await run(["wait", jobId], {
      job: () => {
        interruption.abort();
        return new Promise(() => {});
      },
      cancel: () => { wasCancelled = true; },
    }, interruption.signal);
    assert.equal(exitCode, 130);
    assert.equal(wasCancelled, false);
  });

  it("exits4NamingTheJobWhenUnreachableForOverTenMinutes", async () => {
    const { exitCode, err } = await run(["wait", jobId], { job: () => { throw new MacUnreachableError("Network is unreachable"); } });
    assert.equal(exitCode, 4);
    assert.equal(err.at(-1), `Gave up after 10 minutes. Job ${jobId} keeps running on the Mac; check it with mac-test status.`);
  });

  it("exits6WithTheCommandToRunAgainWhenTheJobHasNotEndedAtTheTimeout", async () => {
    const { exitCode, out, err } = await runTimedWait(["--timeout", "270"], jobResult("building", "Building"));
    assert.equal(exitCode, 6);
    assert.equal(out.at(-1), `Job ${jobId} has not ended after 270 s (building: Building); run mac-test wait ${jobId} --timeout 270 again`);
    assert.deepEqual(err, []);
  });

  it("asksForNoMoreThanTheSecondsLeftInTheLastPoll", async () => {
    const { askedWaitSeconds } = await runTimedWait(["--timeout", "70"], jobResult("building", "Building"));
    assert.deepEqual(askedWaitSeconds, [30, 30, 10]);
  });

  it("printsTheResultsOfAJobThatEndsBeforeTheTimeout", async () => {
    const { exitCode, out } = await runTimedWait(["--timeout", "270"], jobResult("building", "Building"), finishedJob("passed"));
    assert.equal(exitCode, 0);
    assert.equal(out.at(-1), "passed (exit 0)");
  });

  it("followsPastAnyTimeoutLimitWithoutTheOption", async () => {
    const stillBuilding = Array<unknown>(300).fill(jobResult("building", "Building"));
    const { exitCode, askedWaitSeconds } = await runTimedWait([], ...stillBuilding, finishedJob("passed"));
    assert.equal(exitCode, 0);
    assert.equal(askedWaitSeconds.length, 301);
    assert.ok(askedWaitSeconds.every((seconds) => seconds === 30));
  });

  it("exits4WithTheCommandToRunAgainWhenUnreachableAtTheTimeout", async () => {
    const { exitCode, err } = await run(["wait", jobId, "--timeout", "20"], { job: () => { throw new MacUnreachableError("Network is unreachable"); } });
    assert.equal(exitCode, 4);
    assert.equal(
      err.at(-1),
      `Mac unreachable (Network is unreachable): call mac_status once to reopen the connection, then run mac-test wait ${jobId} --timeout 20 again; do not loop.`,
    );
  });

  it("reportsAFailureOfTheMacAnswerForAnUnknownJob", async () => {
    const { exitCode, err } = await run(["wait", jobId], { job: () => { throw new Error(`No such job ${jobId}`); } });
    assert.equal(exitCode, 70);
    assert.deepEqual(err, [`No such job ${jobId}`]);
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
      internal_disk_free_bytes: 104_000_000_000,
      stage_bytes: 700_000,
    };
    const { exitCode, out } = await run(["status"], { status: () => status });
    assert.equal(exitCode, 0);
    assert.equal(out[0], "build: free");
    assert.match(out[1] ?? "", new RegExp(`^mac-desktop: agent job ${jobId} since \\d\\d:\\d\\d$`));
    assert.ok(out.includes("Queue: 1 job"));
    assert.ok(out.includes("  20260101-000001-abcdef waiting_for_lock: Waiting for mac-desktop"));
    assert.ok(out.includes("Disk free: 123.4 GB"));
    assert.ok(out.includes("Internal disk: 104.0 GB free, test stages 700.0 kB"));
    assert.ok(out.includes("Xcode: 26.1"));
    assert.ok(out.includes("Wi-Fi: RSSI -25 dBm, 2401 Mbit/s"));
    assert.ok(out.includes("Memory pressure: normal"));
  });

  it("namesTheNextJobWaitingForAResource", async () => {
    const waiting = [
      { job_id: jobId, client: "ci" as const, submitted_at: "2026-01-01T14:03:00Z" },
      { job_id: "20260101-000001-abcdef", client: "agent" as const, submitted_at: "2026-01-01T14:01:00Z" },
    ];
    const status: StatusResult = {
      ...noStatusJobs,
      resources: [
        { name: "build", holder: null, waiting: [] },
        { name: "mac-desktop", holder: { job_id: jobId, client: "agent", since: "2026-01-01T14:02:00Z" }, waiting },
      ],
    };
    const { out } = await run(["status"], { status: () => status });
    assert.equal(out[0], "build: free");
    assert.match(out[1] ?? "", new RegExp(`^mac-desktop: agent job ${jobId} since \\d\\d:\\d\\d, 2 waiting \\(next: ci job ${jobId}\\)$`));
  });

  it("rendersASessionHolderAndListsActiveSessions", async () => {
    const sessionId = "20260101-140200-abcdef";
    const status: StatusResult = {
      ...noStatusJobs,
      resources: [{ name: "mac-desktop", holder: { session_id: sessionId, client: "agent", since: "2026-01-01T14:02:00Z" } }],
      sessions: [{ session_id: sessionId, target: "desktop", state: "active", message: "Running" }] as StatusResult["sessions"],
    };
    const { out } = await run(["status"], { status: () => status });
    assert.match(out[0] ?? "", new RegExp(`^mac-desktop: agent session ${sessionId} since \\d\\d:\\d\\d$`));
    assert.ok(out.includes("Sessions: 1"));
    assert.ok(out.includes(`  ${sessionId} desktop active: Running`));
  });

  it("reportsUnreadableMemoryPressureAsUnknown", async () => {
    const { out } = await run(["status"]);
    assert.ok(out.includes("Memory pressure: unknown"));
  });

  it("omitsTheInternalDiskLineWhenMacRunDoesNotReportIt", async () => {
    const { out } = await run(["status"]);
    assert.ok(!out.some((line) => line.startsWith("Internal disk:")));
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

describe("wait-session", () => {
  const sessionId = "20260101-140200-abcdef";
  const sessionState = (state: string, message: string, extra: object = {}) => ({
    session_id: sessionId, state, message, target: "desktop", ...extra,
  });
  const waitingFor = (place: string) => sessionState("waiting", `Waiting for mac-desktop: ${place} in line…`);

  it("exits0WhenTheSessionBecomesActive", async () => {
    const { exitCode, out } = await run(["wait-session", sessionId], {
      session: inSequence(waitingFor("2nd"), sessionState("active", "Active")),
    });
    assert.equal(exitCode, 0);
    assert.equal(out.at(-1), `Session ${sessionId} is active`);
  });

  it("asksForThirtySecondsAtATimeSoEveryCallKeepsThePlace", async () => {
    const asked: unknown[][] = [];
    await run(["wait-session", sessionId], {
      session: (...args: unknown[]) => { asked.push(args); return asked.length < 3 ? waitingFor("1st") : sessionState("active", "Active"); },
    });
    assert.deepEqual(asked, [[sessionId, 30], [sessionId, 30], [sessionId, 30]]);
  });

  it("exits70WithTheReasonWhenTheSessionEnds", async () => {
    const { exitCode, err } = await run(["wait-session", sessionId], {
      session: inSequence(
        waitingFor("1st"),
        sessionState("ended", "Nobody polled for 120 s while waiting for mac-desktop", { end_reason: "start_failed" }),
      ),
    });
    assert.equal(exitCode, 70);
    assert.deepEqual(err, [`Session ${sessionId} ended (start_failed): Nobody polled for 120 s while waiting for mac-desktop`]);
  });

  it("exits3WhenTheSessionIsStillNotActiveAtTheTimeout", async () => {
    const { exitCode, err } = await run(["wait-session", sessionId, "--timeout", "3"], { session: () => waitingFor("1st") });
    assert.equal(exitCode, 3);
    assert.deepEqual(err, [`Session ${sessionId} is still not active after 3 s; run mac-test wait-session ${sessionId} --timeout 3 again`]);
  });

  it("asksForNoMoreThanTheSecondsLeft", async () => {
    const askedWaitSeconds: unknown[] = [];
    await run(["wait-session", sessionId, "--timeout", "3"], {
      session: (_sessionId, waitSeconds) => { askedWaitSeconds.push(waitSeconds); return waitingFor("1st"); },
    });
    assert.deepEqual(askedWaitSeconds, [3, 2, 1, 0]);
  });

  it("printsOnlyWhenThePlaceChanges", async () => {
    const { out } = await run(["wait-session", sessionId], {
      session: inSequence(waitingFor("3rd"), waitingFor("3rd"), waitingFor("2nd"), waitingFor("2nd"), sessionState("active", "Active")),
    });
    assert.equal(out.length, 3);
    assert.match(out[0] ?? "", /^\d\d:\d\d:\d\d waiting: Waiting for mac-desktop: 3rd in line…$/);
    assert.match(out[1] ?? "", /2nd in line…$/);
    assert.equal(out[2], `Session ${sessionId} is active`);
  });

  it("keepsAskingThroughAShortOutageAndExits4WhenUnreachableAtTheTimeout", async () => {
    const outage = new MacUnreachableError("Network is unreachable");
    const recovered = await run(["wait-session", sessionId], {
      session: failTimes(2, outage, sessionState("active", "Active")),
    });
    assert.equal(recovered.exitCode, 0);
    assert.deepEqual(recovered.err, ["Mac unreachable (Network is unreachable), retrying"]);

    const unreachable = await run(["wait-session", sessionId, "--timeout", "3"], { session: () => { throw outage; } });
    assert.equal(unreachable.exitCode, 4);
    assert.equal(
      unreachable.err.at(-1),
      `Mac unreachable (Network is unreachable): call mac_status once to reopen the connection, then run mac-test wait-session ${sessionId} --timeout 3 again; do not loop.`,
    );
  });

  it("exits65ForAMalformedSessionId", async () => {
    const { exitCode } = await run(["wait-session", "nope"]);
    assert.equal(exitCode, 65);
  });

  it("exits130WhenInterrupted", async () => {
    const interruption = new AbortController();
    const { exitCode } = await run(["wait-session", sessionId], {
      session: () => { interruption.abort(); return waitingFor("1st"); },
    }, interruption.signal);
    assert.equal(exitCode, 130);
  });
});

describe("gc", () => {
  const gcResult = {
    dry_run: true,
    schedule: "regular",
    free_bytes_before: 200_000_000_000,
    free_bytes_after: 213_400_000_000,
    actions: [
      { rule: "gone-workspace", path: "workspaces/0123456789abcdef", bytes: 13_400_000_000, action: "delete", reason: "source folder is gone" },
      { rule: "old-results", path: "workspaces/fedcba9876543210/results/x", bytes: 512, action: "skip", reason: "job lock is held" },
    ],
    reports: [{ name: "crash-logs", path: "/Users/builder/Library/Logs/DiagnosticReports", bytes: 2_000_000, count: 3 }],
  };
  const twoWorkspaces = () => ({
    workspaces: [
      { workspace_id: "0123456789abcdef", source_path: path.join(home, "dev", "gone"), client: "agent", last_used_at: "" },
      { workspace_id: "fedcba9876543210", source_path: appPath(), client: "agent", last_used_at: "" },
    ],
  });

  it("passesTheGoneWorkspaceAndTheFlagsToMacRun", async () => {
    const gcCalls: unknown[] = [];
    const { exitCode } = await run(["gc", "--dry-run", "--nightly"], {
      workspaces: twoWorkspaces,
      gc: (request: unknown) => { gcCalls.push(request); return gcResult; },
    });
    assert.equal(exitCode, 0);
    assert.deepEqual(gcCalls, [{ isDryRun: true, schedule: "nightly", goneWorkspaceIds: ["0123456789abcdef"] }]);
  });

  it("printsStageActionsWithTheStagePrefix", async () => {
    const stageAction = { rule: "stale-stage", root: "stage", path: "0123456789abcdef", bytes: 700_000, action: "delete", reason: "unused for 9 days" };
    const { out } = await run(["gc", "--dry-run"], {
      workspaces: twoWorkspaces,
      gc: () => ({ ...gcResult, actions: [...gcResult.actions, stageAction] }),
    });
    assert.ok(out.includes("DELETE stale-stage stage/0123456789abcdef (700.0 kB): unused for 9 days"));
  });

  it("printsActionsReportsTotalsAndFreeSpace", async () => {
    const { out } = await run(["gc", "--dry-run"], { workspaces: twoWorkspaces, gc: () => gcResult });
    assert.ok(out.includes("DELETE gone-workspace workspaces/0123456789abcdef (13.4 GB): source folder is gone"));
    assert.ok(out.includes("SKIP old-results workspaces/fedcba9876543210/results/x (512 B): job lock is held"));
    assert.ok(out.includes("Report crash-logs: 2.0 MB in 3 entries (/Users/builder/Library/Logs/DiagnosticReports)"));
    assert.ok(out.includes("Would delete 1, skipped 1, 13.4 GB"));
    assert.ok(out.includes("Free space: 200.0 GB before, 213.4 GB after (estimate)"));
  });

  it("printsTheWarningWhenEveryAgentWorkspaceLooksGone", async () => {
    const allGone = () => ({
      workspaces: [
        { workspace_id: "0123456789abcdef", source_path: path.join(home, "dev", "gone1"), client: "agent", last_used_at: "" },
        { workspace_id: "fedcba9876543210", source_path: path.join(home, "dev", "gone2"), client: "agent", last_used_at: "" },
      ],
    });
    const gcCalls: unknown[] = [];
    const { out } = await run(["gc"], { workspaces: allGone, gc: (request: unknown) => { gcCalls.push(request); return gcResult; } });
    assert.ok(out.some((line) => line.startsWith("WARNING all 2 agent workspaces look gone")));
    assert.deepEqual(gcCalls, [{ isDryRun: false, schedule: undefined, goneWorkspaceIds: [] }]);
  });

  it("exits3WhenAnotherGcHoldsTheLock", async () => {
    const { exitCode, err } = await run(["gc"], { workspaces: twoWorkspaces, gc: () => { throw new MacBusyError("another gc is running"); } });
    assert.equal(exitCode, 3);
    assert.deepEqual(err, ["another gc is running"]);
  });

  it("exits4WhenTheMacIsUnreachable", async () => {
    const { exitCode } = await run(["gc", "--dry-run"], { workspaces: () => { throw new MacUnreachableError("Network is unreachable"); } });
    assert.equal(exitCode, 4);
  });
});

describe("drain", () => {
  const drainStatus = (runningJobs: string[], isSafe: boolean) => ({ draining: true, running_jobs: runningJobs, active_sessions: [], safe_to_restart: isSafe });

  it("waitsUntilTheMacIsSafeToRestartThenSaysHowToResume", async () => {
    const { exitCode, out } = await run(["drain"], { drain: inSequence(drainStatus([jobId], false), drainStatus([jobId], false), drainStatus([], true)) });
    assert.equal(exitCode, 0);
    assert.deepEqual(out.slice(0, 2), [
      `Draining, no new jobs accepted: 1 running job, 0 active sessions (${jobId})`,
      `Draining, no new jobs accepted: 1 running job, 0 active sessions (${jobId})`,
    ]);
    assert.ok(out.includes("No jobs or sessions are running: the Mac can be updated or restarted now."));
    assert.equal(out.at(-1), "Afterwards run 'mac-test drain --resume' to accept jobs again.");
  });

  it("pollsEvery30SecondsAndAlwaysAsksForDrainingNeverResuming", async () => {
    const drainCalls: unknown[] = [];
    const answers = [drainStatus([jobId], false), drainStatus([jobId], false), drainStatus([], true)];
    const node = createFakeNode({ drain: (request: unknown) => { drainCalls.push(request); return answers.shift(); } });
    const sleeps: number[] = [];
    const advanceClock = node.sleep;
    node.sleep = async (ms) => { sleeps.push(ms); await advanceClock(ms); };
    await runCli(["drain"], { node, out: () => {}, err: () => {}, host: emptyHost });
    assert.deepEqual(drainCalls, [{ isResume: false }, { isResume: false }, { isResume: false }]);
    assert.deepEqual(sleeps, [30_000, 30_000]);
  });

  it("stopsWaitingOnInterruptAndSaysDrainingStaysOn", async () => {
    const interruption = new AbortController();
    const { exitCode, out } = await run(["drain"], { drain: () => { interruption.abort(); return drainStatus([jobId], false); } }, interruption.signal);
    assert.equal(exitCode, 130);
    assert.match(out.at(-1) ?? "", /^Stopped waiting; the Mac is still draining/);
  });

  it("resumeCallsDrainWithResumeAndReportsAcceptingJobs", async () => {
    const drainCalls: unknown[] = [];
    const { exitCode, out } = await run(["drain", "--resume"], {
      drain: (request: unknown) => { drainCalls.push(request); return { ...drainStatus([], true), draining: false }; },
    });
    assert.equal(exitCode, 0);
    assert.deepEqual(drainCalls, [{ isResume: true }]);
    assert.deepEqual(out, ["The Mac accepts jobs again"]);
  });
});

describe("reap", () => {
  it("listsEndedSessionsAndRemovedSimulatorCopies", async () => {
    const { exitCode, out } = await run(["reap"], { reap: () => ({ sessions_ended: ["20260101-000000-abcdef"], simulator_copies_removed: [] }) });
    assert.equal(exitCode, 0);
    assert.deepEqual(out, ["Sessions ended: 20260101-000000-abcdef", "Simulator copies removed: none"]);
  });
});

describe("doctor", () => {
  const macChecks = [
    { name: "disk", status: "pass", detail: "ok", fix: "" },
    { name: "xcode", status: "warn", detail: "license not accepted", fix: "sudo xcodebuild -license" },
  ];

  it("printsVmChecksThenMacChecksWithFixesUnderProblemsAndExits1OnAFailure", async () => {
    const { exitCode, out } = await run(["doctor"], { doctor: () => ({ checks: macChecks }) });
    const names = out.filter((line) => /^[A-Z]+ [\w-]+:/.test(line)).map((line) => line.split(" ")[1]);
    assert.deepEqual(names.slice(0, 10), [
      "ssh-alias:", "host-key:", "egress-rule:", "mac-reachable:", "forced-command:",
      "vm-install:", "mcp-registered:", "no-managed-mcp:", "timers:", "dev-mode:",
    ]);
    assert.ok(out.includes("PASS disk: ok"));
    assert.ok(out.includes("WARN xcode: license not accepted"));
    assert.equal(out[out.indexOf("WARN xcode: license not accepted") + 1], "  fix: sudo xcodebuild -license");
    assert.ok(!out.includes("  fix: "));
    assert.equal(exitCode, 1);
  });

  it("passesInteractiveToTheMac", async () => {
    const doctorCalls: unknown[] = [];
    await run(["doctor", "--interactive"], { doctor: (request: unknown) => { doctorCalls.push(request); return { checks: [] }; } });
    assert.deepEqual(doctorCalls, [{ isInteractive: true }]);
  });

  it("exits4StillPrintingVmChecksWhenTheMacIsUnreachable", async () => {
    const { exitCode, out, err } = await run(["doctor"], { doctor: () => { throw new MacUnreachableError("Network is unreachable"); } });
    assert.equal(exitCode, 4);
    assert.ok(out.some((line) => line.startsWith("FAIL mac-reachable: unreachable: Network is unreachable")));
    assert.ok(out.some((line) => line.startsWith("PASS dev-mode")));
    assert.deepEqual(err, ["Mac unreachable: its own checks were not run"]);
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
