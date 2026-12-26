import * as fs from "node:fs/promises";
import * as os from "node:os";
import { setTimeout as delay } from "node:timers/promises";
import { InternalError, MacUnreachableError, WorkspaceBusyError } from "./errors.ts";
import { requireJobId } from "./ids.ts";
import {
  createMacRunClient,
  defaultRunMacRun,
  isTerminalState,
  jobCallMarginSeconds,
  type Action,
  type CancelResult,
  type JobResult,
  type MacRunClient,
  type Platform,
  type ResultsResult,
  type StatusResult,
  type SubmitResult,
  type TestKind,
} from "./mac-run.ts";
import { describeSshFailure, remoteShellFromEnvironment, runProcess } from "./remote.ts";
import { retryWhileUnreachable } from "./retry.ts";
import { resolveSyncTarget } from "./source-path.ts";
import {
  buildDownloadArgv,
  buildUploadArgv,
  classifyRsyncExit,
  localResultsDirectory,
  resolveInsideDirectory,
  resultsRootFromEnvironment,
} from "./sync.ts";

const rsyncTimeoutMs = 30 * 60 * 1000;

export interface MacNode {
  macRun: MacRunClient;
  remoteShell: string[];
  resultsRoot: string;
  runProcess: typeof runProcess;
  now: () => number;
  /** Resolves early when `signal` aborts. */
  sleep: (ms: number, signal?: AbortSignal) => Promise<void>;
  home: string;
}

export function createMacNodeFromEnvironment(env = process.env, home = os.homedir()): MacNode {
  const remoteShell = remoteShellFromEnvironment(env);
  return {
    macRun: createMacRunClient(defaultRunMacRun(remoteShell)),
    remoteShell,
    resultsRoot: resultsRootFromEnvironment(env, home),
    runProcess,
    now: Date.now,
    sleep: (ms, signal) => delay(ms, undefined, { signal }).catch(() => {}),
    home,
  };
}

export interface StartJobRequest {
  path: string;
  action: Action;
  platform: Platform;
  kind?: TestKind;
  scheme?: string;
  device?: string;
  only?: string[];
  /** Per-test time limit of a UI run, 1 to 600; the Mac applies 300 when absent. */
  testTimeoutSeconds?: number;
  /** Move the workspace's DerivedData on the Mac to the trash before the job builds. */
  clean?: boolean;
}

export interface CallOptions {
  /** Epoch milliseconds after which an unreachable Mac is reported instead of retried. */
  deadlineMs: number;
  onUnreachable?: (error: MacUnreachableError) => void;
}

export interface FetchResultsOptions extends CallOptions {
  /** Epoch milliseconds at which a download still running is killed; absent, it may take rsync's full time limit. */
  downloadDeadlineMs?: number;
}

export interface FetchedResults {
  results: ResultsResult;
  /** Where the results were downloaded; absent when the job has nothing to download yet. */
  localResultsDirectory?: string;
  /** Absolute local paths of the failure screenshots. */
  failureScreenshots: string[];
  /** Absolute local paths of the failure preview JPEGs. */
  failurePreviews: string[];
}

export function retryWhileMacUnreachable<Result>(
  node: MacNode,
  options: CallOptions,
  operation: () => Promise<Result>,
): Promise<Result> {
  return retryWhileUnreachable(operation, { ...options, now: node.now, sleep: node.sleep });
}

export async function startJob(node: MacNode, request: StartJobRequest, options: CallOptions): Promise<SubmitResult> {
  const { sourceRoot, subdir, branch } = await resolveSyncTarget(request.path, { home: node.home });
  const workspace = await retryWhileMacUnreachable(node, options, () =>
    node.macRun.workspaceInit({ sourcePath: sourceRoot, branch }),
  );
  await requireIdleWorkspace(node, workspace.workspace_id, options);

  const uploadArgv = buildUploadArgv({ remoteShell: node.remoteShell, sourceRoot, srcPath: workspace.src_path });
  await retryWhileMacUnreachable(node, options, () => runRsync(node, uploadArgv));

  return submitOnce(node, {
    workspaceId: workspace.workspace_id,
    action: request.action,
    platform: request.platform,
    kind: request.kind,
    subdir,
    scheme: request.scheme,
    device: request.device,
    only: request.only,
    testTimeoutSeconds: request.testTimeoutSeconds,
    clean: request.clean,
  });
}

async function requireIdleWorkspace(node: MacNode, workspaceId: string, options: CallOptions): Promise<void> {
  const status = await retryWhileMacUnreachable(node, options, () => node.macRun.status());
  const runningJob = status.jobs.find((job) => job.workspace_id === workspaceId);
  if (runningJob !== undefined) {
    throw new WorkspaceBusyError(
      runningJob.job_id,
      `Job ${runningJob.job_id} (${runningJob.state}) is still running in this workspace; wait for it with mac_wait or cancel it with mac_cancel`,
    );
  }
}

/** Not retried: a submit that timed out may have queued a job, and a second one would duplicate it. */
async function submitOnce(node: MacNode, request: Parameters<MacRunClient["submit"]>[0]): Promise<SubmitResult> {
  try {
    return await node.macRun.submit(request);
  } catch (error) {
    if (error instanceof MacUnreachableError) {
      throw new MacUnreachableError(
        error.reason,
        `Mac unreachable while submitting (${error.reason}); a job may have been queued. Starting again reports it as workspace_busy with its job id.`,
      );
    }
    throw error;
  }
}

async function runRsync(node: MacNode, argv: string[], timeoutMs = rsyncTimeoutMs): Promise<void> {
  const result = await node.runProcess(argv, { timeoutMs });
  switch (classifyRsyncExit(result.exitCode, result.timedOut)) {
    case "success":
      return;
    case "unreachable":
      throw new MacUnreachableError(describeSshFailure(result.stderr));
    case "failed":
      throw new InternalError(`rsync failed with exit code ${result.exitCode}: ${describeSshFailure(result.stderr)}`);
  }
}

export async function pollJob(
  node: MacNode,
  jobId: string,
  query: { waitSeconds: number; logOffset: number; maxLogBytes: number },
  options: CallOptions,
): Promise<JobResult> {
  requireJobId(jobId);
  return retryWhileMacUnreachable(node, options, () => {
    const secondsLeft = Math.floor((options.deadlineMs - node.now()) / 1000);
    const waitSeconds = Math.min(query.waitSeconds, Math.max(0, secondsLeft - jobCallMarginSeconds));
    return node.macRun.job(jobId, { ...query, waitSeconds });
  });
}

export async function fetchResults(node: MacNode, jobId: string, options: FetchResultsOptions): Promise<FetchedResults> {
  requireJobId(jobId);
  const results = await retryWhileMacUnreachable(node, options, () => node.macRun.results(jobId));
  if (!isTerminalState(results.state) || results.results_directory === undefined) {
    return { results, failureScreenshots: [], failurePreviews: [] };
  }

  const directory = localResultsDirectory(node.resultsRoot, results.workspace_id, jobId);
  await fs.mkdir(directory, { recursive: true });
  const downloadArgv = buildDownloadArgv({
    remoteShell: node.remoteShell,
    workspaceId: results.workspace_id,
    jobId,
    destination: directory,
  });
  await retryWhileMacUnreachable(node, options, () => {
    if (options.downloadDeadlineMs === undefined) return runRsync(node, downloadArgv);
    const timeLeftMs = options.downloadDeadlineMs - node.now();
    if (timeLeftMs <= 0) throw new MacUnreachableError("no time left to download the results");
    return runRsync(node, downloadArgv, timeLeftMs);
  });

  const resolveAll = (relativePaths: string[] = []) =>
    relativePaths
      .map((relativePath) => resolveInsideDirectory(directory, relativePath))
      .filter((resolved) => resolved !== undefined);
  return {
    results,
    localResultsDirectory: directory,
    failureScreenshots: resolveAll(results.summary?.failure_screenshots),
    failurePreviews: resolveAll(results.summary?.failure_previews),
  };
}

export async function cancelJob(node: MacNode, jobId: string, options: CallOptions): Promise<CancelResult> {
  requireJobId(jobId);
  return retryWhileMacUnreachable(node, options, () => node.macRun.cancel(jobId));
}

/** One attempt only, so mac_status answers promptly when the Mac is down. */
export function readMacStatus(node: MacNode): Promise<StatusResult> {
  return node.macRun.status();
}
