#!/usr/bin/env node
import * as path from "node:path";
import { parseArgs } from "node:util";
import { requireSessionId } from "../core/ids.ts";
import { InvalidInputError, MacBusyError, MacUnreachableError, PathNotAllowedError, WorkspaceBusyError } from "../core/errors.ts";
import {
  cancelJob,
  createMacNodeFromEnvironment,
  retryWhileMacUnreachable,
  fetchResults,
  pollJob,
  readMacStatus,
  startJob,
  type FetchedResults,
  type MacNode,
  type StartJobRequest,
} from "../core/jobs.ts";
import {
  isTerminalState,
  jobCallMarginSeconds,
  type DoctorCheck,
  type DrainResult,
  type JobOutcome,
  type JobResult,
  type Platform,
  type ReapResult,
  type ResourceStatus,
  type StatusResult,
  type TestKind,
} from "../core/mac-run.ts";
import {
  createHostProbes,
  runCleanup,
  runDoctor,
  setDraining,
  type CleanupReport,
  type CleanupRequest,
  type DoctorReport,
  type HostProbes,
} from "../core/maintenance.ts";
import { appendSessionNote } from "../core/sessions.ts";

export interface CliIo {
  node: MacNode;
  out: (line: string) => void;
  err: (line: string) => void;
  /** Aborted when the user presses Ctrl-C. */
  interrupted?: AbortSignal;
  /** What `doctor` reads from this machine. */
  host: HostProbes;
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
const exitCodeJobStillRunning = 6;
const exitCodeInternal = 70;
const exitCodeInterrupted = 130;

const startDeadlineMs = 120_000;
const pollWaitSeconds = 30;
const resultsDeadlineMs = 120_000;
const cancelDeadlineMs = 30_000;
const giveUpAfterUnreachableMs = 10 * 60_000;
const maintenanceDeadlineMs = 120_000;
const drainPollIntervalMs = 30_000;
/** Pause between two checks of a waiting session, so an answer that returns at once never makes a busy loop. */
const waitSessionPauseMs = 1000;
const waitSessionPollSeconds = 30;
const defaultWaitTimeoutSeconds = 3600;
const maxWaitTimeoutSeconds = 7200;

const platforms = ["macos", "ios-sim", "mac-catalyst"] as const;
const testKinds = ["package", "unit", "ui", "hidden-ui", "all"] as const;
const usage = `Usage:
  mac-test status
  mac-test wait <job-id> [--timeout SECONDS]
  mac-test wait-session <session-id> [--timeout SECONDS]
  mac-test build <path> --platform macos|ios-sim|mac-catalyst [--scheme S] [--device D] [--clean]
  mac-test test <path> --kind package|unit|ui|hidden-ui|all --platform macos|ios-sim [--scheme S] [--device D] [--only X]... [--test-timeout SECONDS] [--clean]
  mac-test gc [--dry-run] [--nightly | --weekly]
  mac-test drain [--resume]
  mac-test reap
  mac-test doctor [--interactive]
  mac-test --help

--platform mac-catalyst (build only): the app's iOS code built to run on the Mac, for a live session. It is a light copy, not an iPhone; Apple's simulator is the final check.
--device (ios-sim): iphone (default), ipad, or a simulator model name such as "iPhone 16e"; each run uses its own copy, deleted afterwards.
--clean (build and test): remove this workspace's DerivedData on the Mac before the job builds, for when stale build products break a build; it forces a full rebuild, so do not use it routinely.
--kind hidden-ui (macOS, Carrel Writer only): UI tests against hidden copies of the app, without the desktop. Run a test that is not supported there with --kind ui.
--test-timeout (ui, hidden-ui and all): time limit of each UI test in seconds, 1 to 600, default 300; a test that runs longer fails by name.

wait follows a job that mac_build or mac_test started until it ends, then prints the results like test does and exits with the same code. A subagent's prompt cache expires after 5 minutes: if you are a subagent (started by another agent with its Agent tool), run "mac-test wait <job-id> --timeout 270" in the foreground with a command timeout of 330000 ms; on exit 6 run it again at once, until it exits with another code. Otherwise run "mac-test wait <job-id>" once as a background command, with a timeout of at least 90 minutes (5400000 ms), because a job can wait 60 minutes for the Mac and then run; do not poll mac_job from the conversation. --timeout: 1 to 7200 seconds, no limit by default; it exits 6 when the job has not ended by then. Ctrl-C or killing it leaves the job running; it exits 4 after 10 minutes without the Mac, or at the timeout when the Mac is then unreachable.

wait-session waits until a UI session that waits in line for its resource is active, and keeps its place meanwhile: a waiting session gives up its place 120 s after the last poll, and wait-session asks about it at least every 30 s. If you are a subagent (started by another agent with its Agent tool), run "mac-test wait-session <session-id> --timeout 270" in the foreground with a command timeout of 330000 ms; on exit 3 run it again at once, until it exits with another code. Otherwise run "mac-test wait-session <session-id>" once as a background command, with a timeout of at least 65 minutes (3900000 ms). --timeout: 1 to 7200 seconds, default 3600. It exits 0 when the session is active, 70 when it ended, 3 when still not active at the timeout, 4 when the Mac was unreachable at the last check, 130 when interrupted.

gc deletes old workspaces, results and build folders on the Mac; --dry-run lists what it would do. drain stops new jobs and waits until the Mac can be updated or restarted; drain --resume accepts jobs again. reap ends sessions whose keeper died and removes stale simulator copies. doctor checks the VM and the Mac and prints a fix for each problem.

The owner updates the installed mac-node with "sh update-mac-node.sh" on their own computer (README "Updating");
agents never run it.

Exit codes: 0 passed, 1 tests failed, 2 build failed, 3 Mac busy past the wait limit, 4 Mac unreachable,
5 cancelled, 6 job still running (wait --timeout), 64 usage error, 65 invalid input, 70 error, 130 interrupted.`;

class UsageError extends Error {}

type Command =
  | { name: "help" }
  | { name: "status" }
  | { name: "wait"; jobId: string; timeoutSeconds?: number }
  | { name: "wait-session"; sessionId: string; timeoutSeconds?: number }
  | { name: "gc"; request: CleanupRequest }
  | { name: "drain"; isResume: boolean }
  | { name: "reap" }
  | { name: "doctor"; isInteractive: boolean }
  | { name: "job"; request: StartJobRequest };

const sharedOptions = {
  platform: { type: "string" },
  scheme: { type: "string" },
  device: { type: "string" },
  clean: { type: "boolean" },
} as const;
const waitOptions = { timeout: { type: "string" } } as const;
const testOptions = {
  ...sharedOptions,
  kind: { type: "string" },
  only: { type: "string", multiple: true },
  "test-timeout": { type: "string" },
} as const;

const gcOptions = {
  "dry-run": { type: "boolean" },
  nightly: { type: "boolean" },
  weekly: { type: "boolean" },
} as const;

function requireOneOf<Value extends string>(optionName: string, value: string | undefined, allowed: readonly Value[]): Value {
  const match = allowed.find((candidate) => candidate === value);
  if (match === undefined) {
    throw new UsageError(`--${optionName} must be one of ${allowed.join("|")}`);
  }
  return match;
}

function parseTestTimeoutSeconds(text: string | undefined): number | undefined {
  if (text === undefined) {
    return undefined;
  }
  const seconds = Number(text);
  if (!Number.isInteger(seconds)) {
    throw new UsageError("--test-timeout must be a whole number of seconds");
  }
  return seconds;
}

function parseWaitTimeoutSeconds(text: string | undefined): number | undefined {
  if (text === undefined) {
    return undefined;
  }
  const seconds = Number(text);
  if (!Number.isInteger(seconds) || seconds < 1 || seconds > maxWaitTimeoutSeconds) {
    throw new UsageError(`--timeout must be a whole number of seconds from 1 to ${maxWaitTimeoutSeconds}`);
  }
  return seconds;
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
    case "wait": {
      const { values, positionals } = parseOptions(rest, waitOptions, 1, "job-id");
      return { name: "wait", jobId: positionals[0] ?? "", timeoutSeconds: parseWaitTimeoutSeconds(values.timeout) };
    }
    case "wait-session": {
      const { values, positionals } = parseOptions(rest, waitOptions, 1, "session-id");
      return { name: "wait-session", sessionId: positionals[0] ?? "", timeoutSeconds: parseWaitTimeoutSeconds(values.timeout) };
    }
    case "gc": {
      const { values } = parseOptions(rest, gcOptions, 0);
      if (values.nightly && values.weekly) {
        throw new UsageError("--nightly and --weekly cannot be combined");
      }
      const schedule = values.nightly ? "nightly" : values.weekly ? "weekly" : undefined;
      return { name: "gc", request: { isDryRun: values["dry-run"] === true, schedule } };
    }
    case "drain":
      return { name: "drain", isResume: parseOptions(rest, { resume: { type: "boolean" } }, 0).values.resume === true };
    case "reap":
      parseOptions(rest, {}, 0);
      return { name: "reap" };
    case "doctor":
      return { name: "doctor", isInteractive: parseOptions(rest, { interactive: { type: "boolean" } }, 0).values.interactive === true };
    case "build": {
      const { values, positionals } = parseOptions(rest, sharedOptions, 1);
      const platform = requireOneOf<Platform>("platform", values.platform, platforms);
      return {
        name: "job",
        request: { path: path.resolve(positionals[0] ?? ""), action: "build", platform, scheme: values.scheme, device: values.device, clean: values.clean },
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
          scheme: values.scheme, device: values.device, only: values.only, clean: values.clean,
          testTimeoutSeconds: parseTestTimeoutSeconds(values["test-timeout"]),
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
  positionalName = "path",
) {
  let parsed;
  try {
    parsed = parseArgs({ args, options, allowPositionals: true, strict: true });
  } catch (error) {
    throw new UsageError(error instanceof Error ? error.message.split("\n")[0] ?? "invalid arguments" : "invalid arguments");
  }
  if (parsed.positionals.length !== positionalCount) {
    throw new UsageError(
      positionalCount === 0 ? `unexpected argument '${parsed.positionals[0]}'` : `expected exactly one <${positionalName}>`,
    );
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
      case "wait":
        return await followJobToResults(command.jobId, io, () => exitCodeInterrupted, command.timeoutSeconds);
      case "wait-session":
        return await waitUntilSessionActive(command.sessionId, command.timeoutSeconds, io);
      case "job":
        return await runJob(command.request, io);
      case "gc":
        return await runGc(command.request, io);
      case "drain":
        return command.isResume ? await resumeAccepting(io) : await drainAndWait(io);
      case "reap":
        return await runReap(io);
      case "doctor":
        return await runDoctorChecks(command.isInteractive, io);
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
  if (error instanceof WorkspaceBusyError || error instanceof MacBusyError) {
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

function describeOwner(owner: { client: string; job_id?: string; session_id?: string }): string {
  return `${owner.client} ${owner.session_id === undefined ? `job ${owner.job_id}` : `session ${owner.session_id}`}`;
}

function describeHolder(holder: NonNullable<ResourceStatus["holder"]>): string {
  return `${describeOwner(holder)} since ${formatLocalTime(Date.parse(holder.since), false)}`;
}

function describeResource({ name, holder, waiting = [] }: ResourceStatus): string {
  const state = holder === null ? "free" : describeHolder(holder);
  const [next] = waiting;
  const waitingNote = next === undefined ? "" : `, ${waiting.length} waiting (next: ${describeOwner(next)})`;
  return `${name}: ${state}${waitingNote}`;
}

function printStatusSummary(status: StatusResult, io: CliIo): void {
  status.resources.forEach((resource) => io.out(describeResource(resource)));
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
  if (status.internal_disk_free_bytes !== undefined && status.stage_bytes !== undefined) {
    io.out(`Internal disk: ${formatBytes(status.internal_disk_free_bytes)} free, test stages ${formatBytes(status.stage_bytes)}`);
  }
  io.out(`Xcode: ${status.xcode_version ?? "unknown"}`);
  io.out(
    status.wifi === null
      ? "Wi-Fi: not connected"
      : `Wi-Fi: RSSI ${status.wifi.rssi_dbm} dBm, ${status.wifi.transmit_rate_mbps} Mbit/s`,
  );
  io.out(`Memory pressure: ${status.memory_pressure ?? "unknown"}`);
}

const byteUnits = ["B", "kB", "MB", "GB", "TB"];

function formatBytes(bytes: number): string {
  let value = bytes;
  let unitIndex = 0;
  while (value >= 1000 && unitIndex < byteUnits.length - 1) {
    value /= 1000;
    unitIndex++;
  }
  return unitIndex === 0 ? `${value} B` : `${value.toFixed(1)} ${byteUnits[unitIndex]}`;
}

/**
 * Asks about the session until it is active (`session --wait-seconds 30` answers as soon as its state changes).
 * On the Mac every such question counts as a poll that keeps a waiting session's place in line.
 */
async function waitUntilSessionActive(sessionId: string, requestedTimeoutSeconds: number | undefined, io: CliIo): Promise<number> {
  requireSessionId(sessionId);
  const timeoutSeconds = requestedTimeoutSeconds ?? defaultWaitTimeoutSeconds;
  const rerunCommand = describeWaitCommand("wait-session", sessionId, requestedTimeoutSeconds);
  let lastReport = "";
  return pollMac(
    {
      timeoutSeconds,
      pauseMs: waitSessionPauseMs,
      rerunCommand,
      timeoutMessage: `Session ${sessionId} is still not active after ${timeoutSeconds} s; run ${rerunCommand} again`,
      check: async (msLeft) => {
        const waitSeconds = waitSecondsWithin(waitSessionPollSeconds, msLeft);
        const answer = await raceInterrupt(io.node.macRun.session(sessionId, waitSeconds), io.interrupted);
        if (answer === interrupted) {
          return exitCodeInterrupted;
        }
        if (answer.state === "active") {
          io.out(appendSessionNote(`Session ${sessionId} is active`, answer));
          return 0;
        }
        if (answer.state === "ended") {
          const ended = `Session ${sessionId} ended (${answer.end_reason ?? "unknown reason"}): ${answer.message}`;
          io.err(appendSessionNote(ended, answer));
          return exitCodeInternal;
        }
        const report = `${answer.state}: ${answer.message}`;
        if (report !== lastReport) {
          lastReport = report;
          io.out(`${formatLocalTime(io.node.now())} ${report}`);
        }
        return undefined;
      },
    },
    io,
  );
}

interface MacPoll {
  timeoutSeconds: number;
  /** The longest pause between two checks. */
  pauseMs: number;
  /** What the agent runs again when the Mac stays unreachable until the timeout. */
  rerunCommand: string;
  /** The last line when the timeout passes while the Mac was reachable. */
  timeoutMessage: string;
  /** One look at the Mac: the exit code once the command is done, undefined to go on. */
  check: (msLeft: number) => Promise<number | undefined>;
}

/** Runs `check` until it gives an exit code or the timeout passes; an unreachable Mac is retried until then. */
async function pollMac(poll: MacPoll, io: CliIo): Promise<number> {
  const { node } = io;
  const deadlineMs = node.now() + poll.timeoutSeconds * 1000;
  let unreachableReason: string | undefined;

  while (true) {
    try {
      const exitCode = await poll.check(deadlineMs - node.now());
      unreachableReason = undefined;
      if (exitCode !== undefined) {
        return exitCode;
      }
    } catch (error) {
      if (!(error instanceof MacUnreachableError)) {
        throw error;
      }
      if (unreachableReason === undefined) {
        io.err(`Mac unreachable (${error.reason}), retrying`);
      }
      unreachableReason = error.reason;
    }

    const millisecondsLeft = deadlineMs - node.now();
    if (millisecondsLeft <= 0) {
      if (unreachableReason !== undefined) {
        io.err(describeUnreachableAtTimeout(unreachableReason, poll.rerunCommand));
        return exitCodeUnreachable;
      }
      io.err(poll.timeoutMessage);
      return exitCodeBusy;
    }
    if ((await raceInterrupt(node.sleep(Math.min(poll.pauseMs, millisecondsLeft)), io.interrupted)) === interrupted) {
      return exitCodeInterrupted;
    }
  }
}

/** The wait to ask the Mac for in one poll: at most `maxSeconds`, and not past what is left of the time limit. */
function waitSecondsWithin(maxSeconds: number, msLeft: number): number {
  return Math.max(0, Math.min(maxSeconds, Math.floor(msLeft / 1000)));
}

function describeWaitCommand(subcommand: "wait" | "wait-session", id: string, timeoutSeconds: number | undefined): string {
  const timeoutOption = timeoutSeconds === undefined ? "" : ` --timeout ${timeoutSeconds}`;
  return `mac-test ${subcommand} ${id}${timeoutOption}`;
}

/** The agent's sandbox cannot open a connection to the Mac: the MCP tools open the one that mac-test reuses. */
function describeUnreachableAtTimeout(reason: string, command: string): string {
  return `Mac unreachable (${reason}): call mac_status once to reopen the connection, then run ${command} again; do not loop.`;
}

async function runGc(request: CleanupRequest, io: CliIo): Promise<number> {
  const report = await runCleanup(io.node, request, { deadlineMs: io.node.now() + maintenanceDeadlineMs });
  printCleanupSummary(report, io);
  return 0;
}

function printCleanupSummary({ gc, goneWorkspaceIds, warnings }: CleanupReport, io: CliIo): void {
  io.out(`Cleanup (${gc.schedule}${gc.dry_run ? ", dry run: nothing was changed" : ""})`);
  if (goneWorkspaceIds.length > 0) {
    io.out(`Workspaces whose source folder is gone: ${goneWorkspaceIds.join(", ")}`);
  }
  for (const action of gc.actions) {
    const path = action.root === "stage" ? `stage/${action.path}` : action.path;
    io.out(`${action.action.toUpperCase()} ${action.rule} ${path} (${formatBytes(action.bytes)}): ${action.reason}`);
  }
  for (const report of gc.reports) {
    io.out(`Report ${report.name}: ${formatBytes(report.bytes)} in ${report.count} entries (${report.path})`);
  }
  const deleted = gc.actions.filter((action) => action.action === "delete");
  const deletedBytes = deleted.reduce((sum, action) => sum + action.bytes, 0);
  io.out(`${gc.dry_run ? "Would delete" : "Deleted"} ${deleted.length}, skipped ${gc.actions.length - deleted.length}, ${formatBytes(deletedBytes)}`);
  io.out(`Free space: ${formatBytes(gc.free_bytes_before)} before, ${formatBytes(gc.free_bytes_after)} after${gc.dry_run ? " (estimate)" : ""}`);
  warnings.forEach((warning) => io.out(`WARNING ${warning}`));
}

const resumeAdvice = "run 'mac-test drain --resume' to accept jobs again";

/** Starts draining, then asks every 30 s until running jobs and sessions are gone. Draining stays on if interrupted. */
async function drainAndWait(io: CliIo): Promise<number> {
  const { node } = io;
  while (true) {
    const status = await setDraining(node, false, { deadlineMs: node.now() + maintenanceDeadlineMs });
    io.out(describeDrainProgress(status));
    if (status.safe_to_restart) {
      io.out("No jobs or sessions are running: the Mac can be updated or restarted now.");
      io.out(`Afterwards ${resumeAdvice}.`);
      return 0;
    }
    if ((await raceInterrupt(node.sleep(drainPollIntervalMs), io.interrupted)) === interrupted) {
      io.out(`Stopped waiting; the Mac is still draining and accepts no new jobs. When done, ${resumeAdvice}.`);
      return exitCodeInterrupted;
    }
  }
}

function describeDrainProgress(status: DrainResult): string {
  const jobs = `${status.running_jobs.length} running ${status.running_jobs.length === 1 ? "job" : "jobs"}`;
  const sessions = `${status.active_sessions.length} active ${status.active_sessions.length === 1 ? "session" : "sessions"}`;
  const ids = [...status.running_jobs, ...status.active_sessions];
  return `Draining, no new jobs accepted: ${jobs}, ${sessions}${ids.length === 0 ? "" : ` (${ids.join(", ")})`}`;
}

async function resumeAccepting(io: CliIo): Promise<number> {
  const status = await setDraining(io.node, true, { deadlineMs: io.node.now() + maintenanceDeadlineMs });
  io.out(status.draining ? "The Mac is still draining" : "The Mac accepts jobs again");
  return 0;
}

async function runReap(io: CliIo): Promise<number> {
  const result = await retryWhileMacUnreachable(io.node, { deadlineMs: io.node.now() + maintenanceDeadlineMs }, () => io.node.macRun.reap());
  printReapSummary(result, io);
  return 0;
}

function printReapSummary(result: ReapResult, io: CliIo): void {
  io.out(`Sessions ended: ${result.sessions_ended.length === 0 ? "none" : result.sessions_ended.join(", ")}`);
  io.out(`Simulator copies removed: ${result.simulator_copies_removed.length === 0 ? "none" : result.simulator_copies_removed.join(", ")}`);
}

async function runDoctorChecks(isInteractive: boolean, io: CliIo): Promise<number> {
  const report = await runDoctor(io.node, io.host, { isInteractive });
  report.checks.forEach((check) => printDoctorCheck(check, io));
  if (report.isMacUnreachable) {
    io.err("Mac unreachable: its own checks were not run");
  }
  return doctorExitCode(report);
}

function printDoctorCheck(check: DoctorCheck, io: CliIo): void {
  io.out(`${check.status.toUpperCase()} ${check.name}: ${check.detail}`);
  if (check.status !== "pass" && check.fix !== "") {
    io.out(`  fix: ${check.fix}`);
  }
}

/** An unreachable Mac wins over failed checks: mac-reachable then fails anyway, and callers act differently on it. */
function doctorExitCode(report: DoctorReport): number {
  if (report.isMacUnreachable) {
    return exitCodeUnreachable;
  }
  return report.checks.some((check) => check.status === "fail") ? 1 : 0;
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

  return followJobToResults(started.job_id, io, () => cancelAfterInterrupt(started.job_id, io));
}

/** Follows the job to its end, prints its results and returns the exit code of its outcome. */
async function followJobToResults(
  jobId: string,
  io: CliIo,
  onInterrupted: () => number | Promise<number>,
  timeoutSeconds?: number,
): Promise<number> {
  const { node } = io;
  const finalJob = await followJob(jobId, io, timeoutSeconds);
  if (finalJob === interrupted) {
    return onInterrupted();
  }
  if (typeof finalJob === "number") {
    return finalJob;
  }

  const fetched = await fetchResults(node, jobId, { deadlineMs: node.now() + resultsDeadlineMs });
  const outcome = finalJob.outcome ?? fetched.results.outcome ?? "error";
  printResults(fetched, outcome, io);
  const exitCode = exitCodeByOutcome[outcome];
  io.out(`${outcome} (exit ${exitCode})`);
  return exitCode;
}

/**
 * Polls until the job ends. Returns an exit code instead when following stops first: the Mac stayed unreachable
 * too long, or `timeoutSeconds` passed. The job is never cancelled here.
 */
async function followJob(jobId: string, io: CliIo, timeoutSeconds?: number): Promise<JobResult | typeof interrupted | number> {
  const { node } = io;
  const deadlineMs = timeoutSeconds === undefined ? Infinity : node.now() + timeoutSeconds * 1000;
  // The Mac waits whole seconds, so less than one left counts as passed.
  const hasTimeoutPassed = () => deadlineMs - node.now() < 1000;
  const rerunCommand = describeWaitCommand("wait", jobId, timeoutSeconds);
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
    const waitSeconds = waitSecondsWithin(pollWaitSeconds, deadlineMs - node.now());
    const pollOptions = { deadlineMs: node.now() + (waitSeconds + jobCallMarginSeconds) * 1000, onUnreachable };
    let job: JobResult | typeof interrupted;
    try {
      job = await raceInterrupt(
        pollJob(node, jobId, { waitSeconds, logOffset, maxLogBytes: 1 }, pollOptions),
        io.interrupted,
      );
    } catch (error) {
      if (!(error instanceof MacUnreachableError)) {
        throw error;
      }
      onUnreachable(error);
      if (hasTimeoutPassed()) {
        io.err(describeUnreachableAtTimeout(error.reason, rerunCommand));
        return exitCodeUnreachable;
      }
      if (node.now() - (unreachableSinceMs ?? node.now()) >= giveUpAfterUnreachableMs) {
        io.err(`Gave up after 10 minutes. Job ${jobId} keeps running on the Mac; check it with mac-test status.`);
        return exitCodeUnreachable;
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
    if (hasTimeoutPassed()) {
      io.out(`Job ${jobId} has not ended after ${timeoutSeconds} s (${progressLine}); run ${rerunCommand} again`);
      return exitCodeJobStillRunning;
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
  if (outcome !== "passed" && results.message !== undefined && results.message !== "") {
    io.out(`Message: ${results.message}`);
  }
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
    summary.warnings?.forEach((warning) => io.out(`WARNING ${warning}`));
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
    host: createHostProbes(),
  });
  process.exit(exitCode);
}

if (import.meta.main) {
  await main();
}
