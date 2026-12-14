import { InternalError } from "./errors.ts";
import { runMacRun } from "./remote.ts";

// Types mirror the JSON in docs/mac-run.md, including its snake_case names. Dates are ISO 8601 strings.

export type JobState = "queued" | "waiting_for_lock" | "building" | "testing" | "finished" | "failed" | "cancelled";

const terminalStates: readonly JobState[] = ["finished", "failed", "cancelled"];

export function isTerminalState(state: JobState): boolean {
  return terminalStates.includes(state);
}
export type JobOutcome = "passed" | "tests_failed" | "build_failed" | "lock_timeout" | "cancelled" | "error";
export type Action = "build" | "test";
export type Platform = "macos" | "ios-sim";
export type TestKind = "package" | "unit" | "ui" | "all";
export type ClientName = "agent" | "ci";

export interface LastResult {
  job_id: string;
  action: Action;
  platform: Platform;
  kind?: TestKind;
  outcome: JobOutcome;
  finished_at: string;
}

export interface WorkspaceMeta {
  source_path: string;
  branch?: string;
  created_at: string;
  last_used_at: string;
  last_result?: LastResult;
}

export interface WorkspaceInitResult {
  workspace_id: string;
  src_path: string;
  meta: WorkspaceMeta;
}

export interface SubmitResult {
  job_id: string;
  workspace_id: string;
  state: JobState;
}

export interface JobResult {
  job_id: string;
  state: JobState;
  message: string;
  updated_at: string;
  outcome?: JobOutcome;
  exit_code?: number;
  log: string;
  log_offset: number;
  log_truncated: boolean;
}

export interface TestFailure {
  test: string;
  target?: string;
  message: string;
  file?: string;
  line?: number;
}

export interface BuildError {
  message: string;
  file?: string;
  line?: number;
}

export interface TestCounts {
  total: number;
  passed: number;
  failed: number;
  skipped: number;
  expected_failures: number;
}

export interface ResultsSummary {
  counts?: TestCounts;
  failures: TestFailure[];
  build_errors: BuildError[];
  log_excerpt: string[];
  failure_screenshots: string[];
}

export interface ResultsResult {
  job_id: string;
  workspace_id: string;
  state: JobState;
  outcome?: JobOutcome;
  exit_code?: number;
  results_directory?: string;
  summary: ResultsSummary | null;
}

export interface CancelResult {
  job_id: string;
  state: JobState;
  outcome?: JobOutcome;
}

export interface ResourceStatus {
  name: string;
  holder: { job_id: string; client: ClientName; since: string } | null;
}

export interface QueuedJob {
  job_id: string;
  state: JobState;
  message: string;
  workspace_id: string;
  action: Action;
  platform: Platform;
  kind?: TestKind;
  client: ClientName;
  submitted_at: string;
}

export interface WifiStatus {
  rssi_dbm: number;
  noise_dbm: number;
  transmit_rate_mbps: number;
}

export type MemoryPressure = "normal" | "warning" | "critical";

export interface StatusResult {
  resources: ResourceStatus[];
  jobs: QueuedJob[];
  disk_free_bytes: number;
  xcode_version: string | null;
  wifi: WifiStatus | null;
  memory_pressure: MemoryPressure | null;
}

export interface SubmitRequest {
  workspaceId: string;
  action: Action;
  platform: Platform;
  kind?: TestKind;
  subdir?: string;
  scheme?: string;
  device?: string;
  only?: string[];
}

export interface JobQuery {
  waitSeconds: number;
  logOffset: number;
  maxLogBytes: number;
}

/** Runs `mac-run <words>` with a deadline and returns stdout. */
export type RunMacRun = (words: readonly string[], timeoutMs: number) => Promise<string>;

export function defaultRunMacRun(shell: readonly string[]): RunMacRun {
  return (words, timeoutMs) => runMacRun(words, { timeoutMs, shell });
}

const quickCallTimeoutMs = 30_000;
const statusTimeoutMs = 20_000;
const submitTimeoutMs = 60_000;
const cancelTimeoutMs = 40_000;
/** How much longer than its remote wait a `job` call may take before it counts as unreachable. */
export const jobCallMarginSeconds = 15;

export function createMacRunClient(run: RunMacRun) {
  async function call<Result>(subcommand: string, args: string[], timeoutMs: number): Promise<Result> {
    return parseJsonObject<Result>(await run([subcommand, ...args], timeoutMs), subcommand);
  }

  return {
    workspaceInit({ sourcePath, branch }: { sourcePath: string; branch?: string }) {
      const args = ["--source-path", sourcePath];
      if (branch !== undefined) {
        args.push("--branch", branch);
      }
      return call<WorkspaceInitResult>("workspace-init", args, quickCallTimeoutMs);
    },

    submit(request: SubmitRequest) {
      const args = [
        "--workspace", request.workspaceId,
        "--action", request.action,
        "--platform", request.platform,
      ];
      const optionalValues = [
        ["--kind", request.kind],
        ["--subdir", request.subdir],
        ["--scheme", request.scheme],
        ["--device", request.device],
      ] as const;
      for (const [option, value] of optionalValues) {
        if (value !== undefined) {
          args.push(option, value);
        }
      }
      for (const only of request.only ?? []) {
        args.push("--only", only);
      }
      return call<SubmitResult>("submit", args, submitTimeoutMs);
    },

    job(jobId: string, { waitSeconds, logOffset, maxLogBytes }: JobQuery) {
      const args = [
        jobId,
        "--wait-seconds", String(waitSeconds),
        "--log-offset", String(logOffset),
        "--max-log-bytes", String(maxLogBytes),
      ];
      return call<JobResult>("job", args, (waitSeconds + jobCallMarginSeconds) * 1000);
    },

    results(jobId: string) {
      return call<ResultsResult>("results", [jobId], quickCallTimeoutMs);
    },

    cancel(jobId: string) {
      return call<CancelResult>("cancel", [jobId], cancelTimeoutMs);
    },

    status() {
      return call<StatusResult>("status", [], statusTimeoutMs);
    },
  };
}

export type MacRunClient = ReturnType<typeof createMacRunClient>;

function parseJsonObject<Result>(stdout: string, subcommand: string): Result {
  let parsed: unknown;
  try {
    parsed = JSON.parse(stdout);
  } catch {
    throw new InternalError(`mac-run ${subcommand} printed output that is not JSON`);
  }
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
    throw new InternalError(`mac-run ${subcommand} printed JSON that is not an object`);
  }
  return parsed as Result;
}
