import assert from "node:assert/strict";
import * as fs from "node:fs/promises";
import * as os from "node:os";
import * as path from "node:path";
import { after, before, beforeEach, describe, it } from "node:test";
import { InternalError, InvalidInputError, MacUnreachableError, WorkspaceBusyError } from "../src/core/errors.ts";
import { cancelJob, fetchResults, pollJob, readMacStatus, startJob, type MacNode, type StartJobRequest } from "../src/core/jobs.ts";
import { createMacRunClient, defaultRunMacRun, type MacRunClient, type StatusResult } from "../src/core/mac-run.ts";
import type { ProcessResult } from "../src/core/remote.ts";
import { buildUploadArgv } from "../src/core/sync.ts";

const workspaceId = "0123456789abcdef";
const jobId = "20260101-000000-abcdef";
const remoteShell = ["ssh", "-T"];
const startTime = 1_000_000;
const noStatusJobs: StatusResult = { resources: [], jobs: [], sessions: [], disk_free_bytes: 0, xcode_version: null, wifi: null, memory_pressure: null };
const workspaceInitResult = { workspace_id: workspaceId, src_path: `${workspaceId}/src/`, meta: {} };

type MacRunMethod = keyof MacRunClient;
type Handlers = Partial<Record<MacRunMethod, (...args: any[]) => unknown>>;

let home: string;
let sourceRoot: string;

before(async () => {
  home = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), "jobs-test-")));
  sourceRoot = path.join(home, "dev", "app");
  await fs.mkdir(path.join(sourceRoot, ".git"), { recursive: true });
  await fs.mkdir(path.join(sourceRoot, "Sub"));
});

after(async () => {
  await fs.rm(home, { recursive: true, force: true });
});

function processResult(exitCode: number, stderr = ""): ProcessResult {
  return { exitCode, signal: null, stdout: "", stderr, timedOut: false };
}

function unreachable(): MacUnreachableError {
  return new MacUnreachableError("Connection refused");
}

interface FakeNode {
  node: MacNode;
  calls: string[];
  macRunArgs: Record<MacRunMethod, unknown[][]>;
  rsyncArgvs: string[][];
  sleeps: number[];
}

/** A node whose Mac answers with `handlers` (defaults: an idle Mac), rsync exit codes from `rsyncExits`, and a clock moved only by sleep. */
function createFakeNode(handlers: Handlers = {}, rsyncExits: number[] = []): FakeNode {
  const calls: string[] = [];
  const macRunArgs: Record<MacRunMethod, unknown[][]> = {
    workspaceInit: [], submit: [], job: [], results: [], cancel: [], status: [],
    sessionStart: [], session: [], sessionEnd: [], ui: [], workspaces: [], gc: [], drain: [], reap: [], doctor: [],
  };
  const rsyncArgvs: string[][] = [];
  const sleeps: number[] = [];
  let clock = startTime;
  const defaults: Handlers = {
    workspaceInit: () => workspaceInitResult,
    status: () => noStatusJobs,
    submit: () => ({ job_id: jobId, workspace_id: workspaceId, state: "queued" }),
  };
  const macRun = {} as Record<string, unknown>;
  for (const name of ["workspaceInit", "submit", "job", "results", "cancel", "status", "sessionStart", "session", "sessionEnd", "ui", "workspaces", "gc", "drain", "reap", "doctor"] as const) {
    macRun[name] = async (...args: unknown[]) => {
      calls.push(name);
      macRunArgs[name].push(args);
      return (handlers[name] ?? defaults[name])?.(...args);
    };
  }
  const node: MacNode = {
    macRun: macRun as MacRunClient,
    remoteShell,
    resultsRoot: path.join(home, "results"),
    runProcess: async (argv) => {
      calls.push("rsync");
      rsyncArgvs.push([...argv]);
      return processResult(rsyncExits.shift() ?? 0);
    },
    now: () => clock,
    sleep: async (ms) => {
      sleeps.push(ms);
      clock += ms;
    },
    home,
  };
  return { node, calls, macRunArgs, rsyncArgvs, sleeps };
}

/** Fails with `failure` for the first `times` calls, then returns `value`. */
function failTimes(times: number, failure: Error, value: unknown) {
  let remaining = times;
  return () => {
    if (remaining-- > 0) {
      throw failure;
    }
    return value;
  };
}

function requestInSub(): StartJobRequest {
  return {
    path: path.join(sourceRoot, "Sub"), action: "test", platform: "ios-sim",
    kind: "unit", scheme: "App", device: "iPhone 17", only: ["T/C/m"],
    testTimeoutSeconds: 90, clean: true,
  };
}

function deadlineIn(seconds: number): { deadlineMs: number } {
  return { deadlineMs: startTime + seconds * 1000 };
}

describe("startJob", () => {
  it("initialisesChecksStatusUploadsThenSubmitsWithTheSubdirectoryAndOptions", async () => {
    const fake = createFakeNode();
    const submitted = await startJob(fake.node, requestInSub(), deadlineIn(60));

    assert.deepEqual(fake.calls, ["workspaceInit", "status", "rsync", "submit"]);
    assert.deepEqual(fake.macRunArgs.workspaceInit[0], [{ sourcePath: sourceRoot, branch: undefined }]);
    assert.deepEqual(fake.rsyncArgvs[0], buildUploadArgv({ remoteShell, sourceRoot, srcPath: `${workspaceId}/src/` }));
    assert.deepEqual(fake.macRunArgs.submit[0], [{
      workspaceId, action: "test", platform: "ios-sim", kind: "unit", subdir: "Sub",
      scheme: "App", device: "iPhone 17", only: ["T/C/m"], testTimeoutSeconds: 90, clean: true,
    }]);
    assert.equal(submitted.job_id, jobId);
  });

  it("refusesToSyncWhileAJobRunsInTheWorkspace", async () => {
    const runningJob = { job_id: jobId, state: "building", workspace_id: workspaceId };
    const fake = createFakeNode({ status: () => ({ ...noStatusJobs, jobs: [runningJob] }) });

    await assert.rejects(startJob(fake.node, requestInSub(), deadlineIn(60)), (error) => {
      assert.ok(error instanceof WorkspaceBusyError);
      assert.equal(error.jobId, jobId);
      assert.match(error.message, new RegExp(`Job ${jobId} \\(building\\) is still running`));
      return true;
    });
    assert.deepEqual(fake.calls, ["workspaceInit", "status"]);
  });

  it("ignoresJobsOfOtherWorkspaces", async () => {
    const otherJob = { job_id: jobId, state: "building", workspace_id: "fedcba9876543210" };
    const fake = createFakeNode({ status: () => ({ ...noStatusJobs, jobs: [otherJob] }) });
    await startJob(fake.node, requestInSub(), deadlineIn(60));
    assert.deepEqual(fake.calls, ["workspaceInit", "status", "rsync", "submit"]);
  });

  it("neverRetriesSubmitAndReportsThatAJobMayBeQueued", async () => {
    const fake = createFakeNode({ submit: () => { throw unreachable(); } });

    await assert.rejects(startJob(fake.node, requestInSub(), deadlineIn(600)), (error) => {
      assert.ok(error instanceof MacUnreachableError);
      assert.equal(error.reason, "Connection refused");
      assert.match(error.message, /Mac unreachable while submitting \(Connection refused\); a job may have been queued/);
      return true;
    });
    assert.equal(fake.macRunArgs.submit.length, 1);
    assert.deepEqual(fake.sleeps, []);
  });

  it("reportsTheJobQueuedByAnUnreachableSubmitAsBusyOnTheNextStart", async () => {
    const queuedJob = { job_id: jobId, state: "queued", workspace_id: workspaceId };
    const fake = createFakeNode({ status: () => ({ ...noStatusJobs, jobs: [queuedJob] }) });

    await assert.rejects(
      startJob(fake.node, requestInSub(), deadlineIn(60)),
      (error) => error instanceof WorkspaceBusyError && error.jobId === jobId,
    );
  });

  it("retriesWorkspaceInitWithBackoffWhileTheMacIsUnreachable", async () => {
    const fake = createFakeNode({ workspaceInit: failTimes(2, unreachable(), workspaceInitResult) });
    await startJob(fake.node, requestInSub(), deadlineIn(600));
    assert.deepEqual(fake.sleeps, [2000, 4000]);
    assert.equal(fake.macRunArgs.workspaceInit.length, 3);
  });

  it("reportsTheMacUnreachableWhenTheDeadlineRunsOut", async () => {
    const fake = createFakeNode({ workspaceInit: () => { throw unreachable(); } });
    await assert.rejects(startJob(fake.node, requestInSub(), deadlineIn(5)), MacUnreachableError);
    assert.deepEqual(fake.sleeps, [2000, 3000]);
  });

  it("callsOnUnreachableForEachFailedAttempt", async () => {
    const fake = createFakeNode({ workspaceInit: failTimes(2, unreachable(), workspaceInitResult) });
    const reasons: string[] = [];
    await startJob(fake.node, requestInSub(), { ...deadlineIn(600), onUnreachable: (error) => reasons.push(error.reason) });
    assert.deepEqual(reasons, ["Connection refused", "Connection refused"]);
  });

  it("retriesRsyncAfterExit255", async () => {
    const fake = createFakeNode({}, [255, 0]);
    await startJob(fake.node, requestInSub(), deadlineIn(600));
    assert.equal(fake.rsyncArgvs.length, 2);
    assert.deepEqual(fake.sleeps, [2000]);
  });

  it("failsWithInternalErrorWhenRsyncExits23", async () => {
    const fake = createFakeNode({}, [23]);
    await assert.rejects(startJob(fake.node, requestInSub(), deadlineIn(600)), (error) => {
      assert.ok(error instanceof InternalError);
      assert.match(error.message, /^rsync failed with exit code 23: /);
      return true;
    });
    assert.equal(fake.macRunArgs.submit.length, 0);
  });

  it("treatsRsyncExit24AsSuccess", async () => {
    const fake = createFakeNode({}, [24]);
    await startJob(fake.node, requestInSub(), deadlineIn(600));
    assert.equal(fake.macRunArgs.submit.length, 1);
  });
});

describe("pollJob", () => {
  const query = { waitSeconds: 60, logOffset: 120, maxLogBytes: 4096 };

  it("capsTheRemoteWaitByTheTimeLeftBeforeTheDeadline", async () => {
    const fake = createFakeNode({ job: () => ({ job_id: jobId }) });
    await pollJob(fake.node, jobId, query, deadlineIn(40));
    assert.deepEqual(fake.macRunArgs.job[0], [jobId, { waitSeconds: 25, logOffset: 120, maxLogBytes: 4096 }]);
  });

  it("doesNotWaitRemotelyWhenLessThanTheMarginIsLeft", async () => {
    const fake = createFakeNode({ job: () => ({ job_id: jobId }) });
    await pollJob(fake.node, jobId, query, deadlineIn(10));
    assert.deepEqual(fake.macRunArgs.job[0], [jobId, { waitSeconds: 0, logOffset: 120, maxLogBytes: 4096 }]);
  });

  it("keepsTheRequestedWaitWhenTheDeadlineIsFarAway", async () => {
    const fake = createFakeNode({ job: () => ({ job_id: jobId }) });
    await pollJob(fake.node, jobId, query, deadlineIn(600));
    assert.deepEqual(fake.macRunArgs.job[0], [jobId, { waitSeconds: 60, logOffset: 120, maxLogBytes: 4096 }]);
  });

  it("recomputesTheWaitOnEachRetry", async () => {
    const fake = createFakeNode({ job: failTimes(1, unreachable(), { job_id: jobId }) });
    await pollJob(fake.node, jobId, query, deadlineIn(40));
    assert.equal((fake.macRunArgs.job[1]?.[1] as { waitSeconds: number }).waitSeconds, 23);
  });
});

describe("fetchResults", () => {
  const terminalResults = {
    job_id: jobId,
    workspace_id: workspaceId,
    state: "finished",
    results_directory: "results/dir",
    summary: { failures: [], build_errors: [], log_excerpt: [], failure_screenshots: ["attachments/a.png", "../../etc/passwd"] },
  };

  it("downloadsATerminalJobAndMapsScreenshotsInsideTheDirectory", async () => {
    const fake = createFakeNode({ results: () => terminalResults });
    const fetched = await fetchResults(fake.node, jobId, deadlineIn(60));

    const directory = path.join(home, "results", workspaceId, jobId);
    assert.equal(fetched.localResultsDirectory, directory);
    assert.deepEqual(fetched.failureScreenshots, [path.join(directory, "attachments", "a.png")]);
    assert.equal((await fs.stat(directory)).isDirectory(), true);
    assert.equal(fake.rsyncArgvs.length, 1);
    assert.equal(fake.rsyncArgvs[0]?.at(-1), `${directory}/`);
  });

  it("mapsFailurePreviewsInsideTheDirectory", async () => {
    const previews = ["1.jpg", "2.jpg"].map((name) => `attachments/previews/${name}`);
    const summary = { ...terminalResults.summary, failure_previews: ["../../etc/passwd", ...previews] };
    const fake = createFakeNode({ results: () => ({ ...terminalResults, summary }) });

    const fetched = await fetchResults(fake.node, jobId, deadlineIn(60));

    const directory = path.join(home, "results", workspaceId, jobId);
    assert.deepEqual(fetched.failurePreviews, previews.map((preview) => path.join(directory, preview)));
  });

  it("doesNotDownloadAJobThatIsStillRunning", async () => {
    const fake = createFakeNode({ results: () => ({ ...terminalResults, state: "testing" }) });
    const fetched = await fetchResults(fake.node, jobId, deadlineIn(60));
    assert.equal(fetched.localResultsDirectory, undefined);
    assert.deepEqual(fetched.failureScreenshots, []);
    assert.equal(fake.rsyncArgvs.length, 0);
  });

  it("doesNotDownloadWhenThereIsNoResultsDirectory", async () => {
    const fake = createFakeNode({ results: () => ({ ...terminalResults, results_directory: undefined }) });
    const fetched = await fetchResults(fake.node, jobId, deadlineIn(60));
    assert.equal(fetched.localResultsDirectory, undefined);
    assert.equal(fake.rsyncArgvs.length, 0);
  });
});

describe("cancelJob and readMacStatus", () => {
  it("retriesCancelWhileUnreachable", async () => {
    const fake = createFakeNode({ cancel: failTimes(1, unreachable(), { job_id: jobId, state: "cancelled" }) });
    const cancelled = await cancelJob(fake.node, jobId, deadlineIn(60));
    assert.equal(cancelled.state, "cancelled");
    assert.deepEqual(fake.sleeps, [2000]);
  });

  it("readsStatusWithASingleAttempt", async () => {
    const fake = createFakeNode({ status: () => { throw unreachable(); } });
    await assert.rejects(readMacStatus(fake.node), MacUnreachableError);
    assert.equal(fake.macRunArgs.status.length, 1);
    assert.deepEqual(fake.sleeps, []);
  });
});

describe("job id validation", () => {
  for (const badJobId of ["-x", "../a"]) {
    it(`rejects${badJobId === "-x" ? "ALeadingDash" : "APathTraversal"}BeforeAnyRemoteCall`, async () => {
      const fake = createFakeNode();
      const options = deadlineIn(60);
      const query = { waitSeconds: 1, logOffset: 0, maxLogBytes: 1 };
      await assert.rejects(pollJob(fake.node, badJobId, query, options), InvalidInputError);
      await assert.rejects(fetchResults(fake.node, badJobId, options), InvalidInputError);
      await assert.rejects(cancelJob(fake.node, badJobId, options), InvalidInputError);
      assert.deepEqual(fake.calls, []);
    });
  }
});

describe("forwarding to the Mac over ssh", () => {
  let scriptDirectory: string;
  let recordedWordsFile: string;

  beforeEach(async () => {
    scriptDirectory = await fs.mkdtemp(path.join(home, "fake-ssh-"));
    recordedWordsFile = path.join(scriptDirectory, "words");
  });

  async function writeFakeSsh(body: string): Promise<string[]> {
    const script = path.join(scriptDirectory, "ssh");
    await fs.writeFile(script, `#!/bin/sh\n${body}\n`, { mode: 0o755 });
    return [script];
  }

  function submitHostileValues(shell: string[]) {
    const client = createMacRunClient(defaultRunMacRun(shell));
    return client.submit({
      workspaceId, action: "test", platform: "ios-sim", scheme: "a'b \"c\" $(id) `id`", device: "iPhone 17 Pro", only: ["T/C/m'1"],
    });
  }

  it("deliversHostileValuesToMacRunExactly", async () => {
    const shell = await writeFakeSsh(
      `sh -c 'eval "set -- $1"; printf "%s\\0" "$@"' sh "$2" > '${recordedWordsFile}'\n` +
        `printf '%s' '{"job_id":"${jobId}","workspace_id":"${workspaceId}","state":"queued"}'`,
    );

    const submitted = await submitHostileValues(shell);

    const recordedWords = (await fs.readFile(recordedWordsFile, "utf8")).split("\0").slice(0, -1);
    assert.deepEqual(recordedWords, [
      "mac-run", "submit",
      "--workspace", workspaceId, "--action", "test", "--platform", "ios-sim",
      "--scheme", "a'b \"c\" $(id) `id`", "--device", "iPhone 17 Pro", "--only", "T/C/m'1",
    ]);
    assert.equal(submitted.job_id, jobId);
  });

  it("reportsMacRunRejectionAsInvalidInput", async () => {
    const shell = await writeFakeSsh(`echo "mac-run: --scheme value must not start with '-'" >&2\nexit 65`);
    await assert.rejects(submitHostileValues(shell), (error) => {
      assert.ok(error instanceof InvalidInputError);
      assert.equal(error.message, "--scheme value must not start with '-'");
      return true;
    });
  });
});
