#!/usr/bin/env node
import * as path from "node:path";
import { parseArgs } from "node:util";
import { InvalidInputError, MacUnreachableError, PathNotAllowedError, WorkspaceBusyError } from "../core/errors.ts";
import {
  cancelJob,
  createMacNodeFromEnvironment,
  fetchResults,
  pollJob,
  readMacStatus,
  startJob,
  type FetchedResults,
  type MacNode,
  type StartJobRequest,
} from "../core/jobs.ts";
import { isTerminalState, type JobOutcome, type JobResult, type Platform, type ResourceStatus, type StatusResult, type TestKind } from "../core/mac-run.ts";

export interface CliIo {
  node: MacNode;
  out: (line: string) => void;
  err: (line: string) => void;
  /** Aborted when the user presses Ctrl-C. */
  interrupted?: AbortSignal;
}

const exitCodeByOutcome: Record<JobOutcome, number> = {
  passed: 0,
  tests_failed: 1,
  build_failed: 2,
  lock_timeout: 3,
  cancelled: 5,
  error: 70,
};
const exitCodeUsage = 64;
const exitCodeInvalidInput = 65;
const exitCodeBusy = 3;
const exitCodeUnreachable = 4;
const exitCodeInternal = 70;
const exitCodeInterrupted = 130;

const startDeadlineMs = 120_000;
const pollDeadlineMs = 45_000;
const pollWaitSeconds = 30;
const resultsDeadlineMs = 120_000;
const cancelDeadlineMs = 30_000;
const giveUpAfterUnreachableMs = 10 * 60_000;

const platforms = ["macos", "ios-sim"] as const;
const testKinds = ["package", "unit", "ui", "all"] as const;

const usage = `Usage:
  mac-test status
  mac-test build <path> --platform macos|ios-sim [--scheme S] [--device D]
  mac-test test <path> --kind package|unit|ui|all --platform macos|ios-sim [--scheme S] [--device D] [--only X]...
  mac-test --help

--device (ios-sim): iphone (default), ipad, or a simulator model name such as "iPhone 16e"; each run uses its own copy, deleted afterwards.

Exit codes: 0 passed, 1 tests failed, 2 build failed, 3 Mac busy past the wait limit, 4 Mac unreachable,
5 cancelled, 64 usage error, 65 invalid input, 70 error, 130 interrupted.`;

class UsageError extends Error {}

type Command =
  | { name: "help" }
  | { name: "status" }
  | { name: "job"; request: StartJobRequest };

const sharedOptions = {
  platform: { type: "string" },
  scheme: { type: "string" },
  device: { type: "string" },
} as const;
const testOptions = {
  ...sharedOptions,
  kind: { type: "string" },
  only: { type: "string", multiple: true },
} as const;

function requireOneOf<Value extends string>(optionName: string, value: string | undefined, allowed: readonly Value[]): Value {
  const match = allowed.find((candidate) => candidate === value);
  if (match === undefined) {
    throw new UsageError(`--${optionName} must be one of ${allowed.join("|")}`);
  }
  return match;
}

function parseCommand(args: string[]): Command {
  const [commandName, ...rest] = args;
  switch (commandName) {
    case "--help":
    case "-h":
      return { name: "help" };
    case "status":
      parseOptions(rest, {}, 0);
      return { name: "status" };
    case "build": {
      const { values, positionals } = parseOptions(rest, sharedOptions, 1);
      const platform = requireOneOf<Platform>("platform", values.platform, platforms);
      return {
        name: "job",
        request: { path: path.resolve(positionals[0] ?? ""), action: "build", platform, scheme: values.scheme, device: values.device },
      };
    }
    case "test": {
      const { values, positionals } = parseOptions(rest, testOptions, 1);
      const kind = requireOneOf<TestKind>("kind", values.kind, testKinds);
      const platform = requireOneOf<Platform>("platform", values.platform, platforms);
      return {
        name: "job",
        request: {
          path: path.resolve(positionals[0] ?? ""), action: "test", platform, kind,
          scheme: values.scheme, device: values.device, only: values.only,
        },
      };
    }
    case undefined:
      throw new UsageError("missing command");
    default:
      throw new UsageError(`unknown command '${commandName}'`);
  }
}

function parseOptions<Options extends NonNullable<Parameters<typeof parseArgs>[0]>["options"]>(
  args: string[],
  options: Options,
  positionalCount: number,
) {
  let parsed;
  try {
    parsed = parseArgs({ args, options, allowPositionals: true, strict: true });
  } catch (error) {
    throw new UsageError(error instanceof Error ? error.message.split("\n")[0] ?? "invalid arguments" : "invalid arguments");
  }
  if (parsed.positionals.length !== positionalCount) {
    throw new UsageError(positionalCount === 0 ? "status takes no arguments" : "expected exactly one <path>");
  }
  return parsed;
}

export async function runCli(args: string[], io: CliIo): Promise<number> {
  let command: Command;
  try {
    command = parseCommand(args);
  } catch (error) {
    if (!(error instanceof UsageError)) {
      throw error;
    }
    io.err(error.message);
    io.err(usage);
    return exitCodeUsage;
  }

  try {
    switch (command.name) {
      case "help":
        io.out(usage);
        return 0;
      case "status":
        return await printStatus(io);
      case "job":
        return await runJob(command.request, io);
    }
  } catch (error) {
    return reportFailure(error, io);
  }
}

function reportFailure(error: unknown, io: CliIo): number {
  io.err(error instanceof Error ? error.message : String(error));
  if (error instanceof PathNotAllowedError || error instanceof InvalidInputError) {
    return exitCodeInvalidInput;
  }
  if (error instanceof WorkspaceBusyError) {
    return exitCodeBusy;
  }
  if (error instanceof MacUnreachableError) {
    return exitCodeUnreachable;
  }
  return exitCodeInternal;
}

function pad(value: number): string {
  return String(value).padStart(2, "0");
}

function formatLocalTime(epochMs: number, withSeconds = true): string {
  const date = new Date(epochMs);
  const hoursAndMinutes = `${pad(date.getHours())}:${pad(date.getMinutes())}`;
  return withSeconds ? `${hoursAndMinutes}:${pad(date.getSeconds())}` : hoursAndMinutes;
}

async function printStatus(io: CliIo): Promise<number> {
  try {
    printStatusSummary(await readMacStatus(io.node), io);
    return 0;
  } catch (error) {
    if (error instanceof MacUnreachableError) {
      io.err(`Mac unreachable (${error.reason})`);
      return exitCodeUnreachable;
    }
    throw error;
  }
}

function describeHolder(holder: NonNullable<ResourceStatus["holder"]>): string {
  const owner = holder.session_id === undefined ? `job ${holder.job_id}` : `session ${holder.session_id}`;
  return `${holder.client} ${owner} since ${formatLocalTime(Date.parse(holder.since), false)}`;
}

function printStatusSummary(status: StatusResult, io: CliIo): void {
  for (const { name, holder } of status.resources) {
    io.out(holder === null ? `${name}: free` : `${name}: ${describeHolder(holder)}`);
  }
  io.out(`Queue: ${status.jobs.length} ${status.jobs.length === 1 ? "job" : "jobs"}`);
  for (const job of status.jobs) {
    io.out(`  ${job.job_id} ${job.state}: ${job.message}`);
  }
  if (status.sessions.length > 0) {
    io.out(`Sessions: ${status.sessions.length}`);
  }
  for (const session of status.sessions) {
    io.out(`  ${session.session_id} ${session.target} ${session.state}: ${session.message}`);
  }
  io.out(`Disk free: ${(status.disk_free_bytes / 1e9).toFixed(1)} GB`);
  io.out(`Xcode: ${status.xcode_version ?? "unknown"}`);
  io.out(
    status.wifi === null
      ? "Wi-Fi: not connected"
      : `Wi-Fi: RSSI ${status.wifi.rssi_dbm} dBm, ${status.wifi.transmit_rate_mbps} Mbit/s`,
  );
  io.out(`Memory pressure: ${status.memory_pressure ?? "unknown"}`);
}

const interrupted = Symbol("interrupted");

/** Resolves to `interrupted` as soon as the signal aborts, without waiting for `work`. */
function raceInterrupt<Value>(work: Promise<Value>, signal?: AbortSignal): Promise<Value | typeof interrupted> {
  if (signal === undefined) {
    return work;
  }
  return new Promise((resolve, reject) => {
    const onAbort = () => resolve(interrupted);
    if (signal.aborted) {
      onAbort();
      return;
    }
    signal.addEventListener("abort", onAbort, { once: true });
    work.then(resolve, reject).finally(() => signal.removeEventListener("abort", onAbort));
  });
}

async function runJob(request: StartJobRequest, io: CliIo): Promise<number> {
  const { node } = io;
  let hasPrintedUnreachable = false;
  // Not raced against Ctrl-C: stopping between submit and its answer would leave a job nobody cancels.
  const started = await startJob(node, request, {
    deadlineMs: node.now() + startDeadlineMs,
    onUnreachable: (error) => {
      if (!hasPrintedUnreachable) {
        hasPrintedUnreachable = true;
        io.err(`Mac unreachable (${error.reason}), retrying`);
      }
    },
  });
  io.out(`Job ${started.job_id} queued (workspace ${started.workspace_id})`);

  const finalJob = await followJob(started.job_id, io);
  if (finalJob === interrupted) {
    return cancelAfterInterrupt(started.job_id, io);
  }
  if (finalJob === undefined) {
    return exitCodeUnreachable;
  }

  const fetched = await fetchResults(node, started.job_id, { deadlineMs: node.now() + resultsDeadlineMs });
  const outcome = finalJob.outcome ?? fetched.results.outcome ?? "error";
  printResults(fetched, outcome, io);
  const exitCode = exitCodeByOutcome[outcome];
  io.out(`${outcome} (exit ${exitCode})`);
  return exitCode;
}

/** Polls until the job ends. Returns undefined when the Mac stayed unreachable too long. */
async function followJob(jobId: string, io: CliIo): Promise<JobResult | typeof interrupted | undefined> {
  const { node } = io;
  let logOffset = 0;
  let lastProgressLine = "";
  let unreachableSinceMs: number | undefined;
  // Called on every failed attempt, including retries inside one poll, so a short outage is reported at once.
  const onUnreachable = (error: MacUnreachableError) => {
    if (unreachableSinceMs !== undefined) {
      return;
    }
    unreachableSinceMs = node.now();
    io.err(
      `Mac unreachable since ${formatLocalTime(unreachableSinceMs)} (${error.reason}), retrying; the job keeps running on the Mac`,
    );
  };

  while (true) {
    const pollOptions = { deadlineMs: node.now() + pollDeadlineMs, onUnreachable };
    let job: JobResult | typeof interrupted;
    try {
      job = await raceInterrupt(
        pollJob(node, jobId, { waitSeconds: pollWaitSeconds, logOffset, maxLogBytes: 1 }, pollOptions),
        io.interrupted,
      );
    } catch (error) {
      if (!(error instanceof MacUnreachableError)) {
        throw error;
      }
      onUnreachable(error);
      if (node.now() - (unreachableSinceMs ?? node.now()) >= giveUpAfterUnreachableMs) {
        io.err(`Gave up after 10 minutes. Job ${jobId} keeps running on the Mac; check it with mac-test status.`);
        return undefined;
      }
      continue;
    }
    if (job === interrupted) {
      return interrupted;
    }

    if (unreachableSinceMs !== undefined) {
      io.out("Mac reachable again");
      unreachableSinceMs = undefined;
    }
    logOffset = job.log_offset;
    const progressLine = `${job.state}: ${job.message}`;
    if (progressLine !== lastProgressLine) {
      lastProgressLine = progressLine;
      io.out(`${formatLocalTime(node.now())} ${progressLine}`);
    }
    if (isTerminalState(job.state)) {
      return job;
    }
  }
}

async function cancelAfterInterrupt(jobId: string, io: CliIo): Promise<number> {
  io.out(`Cancelling job ${jobId}…`);
  try {
    const cancelled = await cancelJob(io.node, jobId, { deadlineMs: io.node.now() + cancelDeadlineMs });
    io.out(`Job ${jobId} is ${cancelled.state}${cancelled.outcome === undefined ? "" : ` (${cancelled.outcome})`}`);
  } catch (error) {
    io.err(error instanceof Error ? error.message : String(error));
  }
  return exitCodeInterrupted;
}

function formatLocation(file: string | undefined, line: number | undefined): string {
  if (file === undefined) {
    return "";
  }
  return line === undefined ? file : `${file}:${line}`;
}

function printResults({ results, localResultsDirectory, failureScreenshots }: FetchedResults, outcome: JobOutcome, io: CliIo): void {
  const summary = results.summary;
  if (summary !== null) {
    if (summary.counts !== undefined) {
      const { passed, failed, skipped, total } = summary.counts;
      io.out(`Tests: ${passed} passed, ${failed} failed, ${skipped} skipped of ${total}`);
    }
    for (const failure of summary.failures) {
      const name = [failure.target, failure.test].filter((part) => part !== undefined).join("/");
      const location = formatLocation(failure.file, failure.line);
      io.out(`FAIL ${name}${location === "" ? "" : ` ${location}`}: ${failure.message}`);
    }
    for (const buildError of summary.build_errors) {
      const location = formatLocation(buildError.file, buildError.line);
      io.out(`ERROR ${location === "" ? "" : `${location}: `}${buildError.message}`);
    }
    if (outcome !== "passed") {
      summary.log_excerpt.forEach((line) => io.out(line));
    }
  }
  failureScreenshots.forEach((screenshot) => io.out(`Screenshot: ${screenshot}`));
  if (localResultsDirectory !== undefined) {
    io.out(`Results: ${localResultsDirectory}`);
  }
}

async function main(): Promise<void> {
  let node: MacNode;
  try {
    node = createMacNodeFromEnvironment();
  } catch (error) {
    console.error(error instanceof Error ? error.message : String(error));
    process.exit(exitCodeInternal);
  }

  const interruption = new AbortController();
  process.on("SIGINT", () => {
    if (interruption.signal.aborted) {
      process.exit(exitCodeInterrupted);
    }
    interruption.abort();
  });

  const exitCode = await runCli(process.argv.slice(2), {
    node,
    out: (line) => console.log(line),
    err: (line) => console.error(line),
    interrupted: interruption.signal,
  });
  process.exit(exitCode);
}

if (import.meta.main) {
  await main();
}
