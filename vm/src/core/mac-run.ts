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
  /** Small JPEGs (relative paths) made at job end; absent when none could be made. */
  failure_previews?: string[];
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
  /** A job holder has job_id; a session holder has session_id. */
  holder: { job_id?: string; session_id?: string; client: ClientName; since: string } | null;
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

export type SessionTarget = "mac" | "ios";
export type SessionState = "starting" | "active" | "ending" | "ended";
export type SessionEndReason = "ended_by_client" | "idle" | "time_limit" | "start_failed" | "keeper_died";

export interface SessionStartResult {
  session_id: string;
  state: SessionState;
  target: SessionTarget;
}

export interface SessionStateResult {
  session_id: string;
  state: SessionState;
  message: string;
  updated_at: string;
  started_at: string;
  ends_at?: string;
  end_reason?: SessionEndReason;
  target: SessionTarget;
  resource?: string;
  app: { path: string; bundle_id: string; executable_name: string; pid?: number };
  simulator?: { udid: string; name: string; model: string };
  home_generation?: number;
  last_activity_at: string;
}

export interface ActiveSession {
  session_id: string;
  target: SessionTarget;
  state: SessionState;
  message: string;
  app_bundle_id: string;
  resource?: string;
  device?: string;
  started_at: string;
  last_activity_at: string;
  ends_at?: string;
}

/** Image pixels are one per point, capped at 1280 px on the long edge; scale is image pixels per point. */
export interface Screenshot {
  mime_type: "image/jpeg";
  data: string;
  width: number;
  height: number;
  scale: number;
}

export type UiAction =
  | "launch" | "terminate" | "reset" | "screenshot" | "tree" | "logs" | "tap" | "type" | "key" | "scroll"
  | "swipe" | "wait-for" | "menu-select" | "window-resize" | "open-url" | "set-location" | "push" | "grant"
  | "device" | "appearance";

/** What `mac-run ui` prints: the action's own result fields (tree, logs, ...) plus a screenshot for most actions. */
export interface UiResult {
  session_id: string;
  action: UiAction;
  screenshot?: Screenshot;
  [resultField: string]: unknown;
}

export type KeyModifier = "cmd" | "shift" | "option" | "control";

/** Each field becomes the `mac-run ui` option of the same name in kebab case; which ones an action takes is up to mac-run. */
export interface UiOptions {
  id?: string;
  label?: string;
  x?: number;
  y?: number;
  text?: string;
  key?: string;
  modifiers?: KeyModifier[];
  direction?: string;
  amount?: number;
  fromX?: number;
  fromY?: number;
  toX?: number;
  toY?: number;
  timeoutSeconds?: number;
  gone?: boolean;
  items?: string[];
  width?: number;
  height?: number;
  url?: string;
  latitude?: number;
  longitude?: number;
  payload?: string;
  service?: string;
  deviceAction?: string;
  mode?: string;
  args?: string[];
  maxDepth?: number;
  maxBytes?: number;
}

export interface StatusResult {
  resources: ResourceStatus[];
  jobs: QueuedJob[];
  sessions: ActiveSession[];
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
const sessionStartTimeoutMs = 30_000;
const sessionEndTimeoutMs = 40_000;
const uiTimeoutMs = 50_000;
/** How much longer than its remote wait a `job` call may take before it counts as unreachable. */
export const jobCallMarginSeconds = 15;

const scalarUiOptions = [
  ["--id", "id"], ["--label", "label"], ["--x", "x"], ["--y", "y"], ["--text", "text"], ["--key", "key"],
  ["--direction", "direction"], ["--amount", "amount"],
  ["--from-x", "fromX"], ["--from-y", "fromY"], ["--to-x", "toX"], ["--to-y", "toY"],
  ["--timeout-seconds", "timeoutSeconds"], ["--width", "width"], ["--height", "height"], ["--url", "url"],
  ["--latitude", "latitude"], ["--longitude", "longitude"], ["--payload", "payload"], ["--service", "service"],
  ["--action", "deviceAction"], ["--mode", "mode"], ["--max-depth", "maxDepth"], ["--max-bytes", "maxBytes"],
] as const satisfies readonly (readonly [string, keyof UiOptions])[];

const repeatedUiOptions = [
  ["--modifier", "modifiers"], ["--item", "items"], ["--arg", "args"],
] as const satisfies readonly (readonly [string, keyof UiOptions])[];

function buildUiArgs(action: UiAction, sessionId: string, options: UiOptions): string[] {
  const args: string[] = [action, "--session", sessionId];
  for (const [flag, field] of scalarUiOptions) {
    const value = options[field];
    if (value !== undefined) {
      args.push(flag, String(value));
    }
  }
  for (const [flag, field] of repeatedUiOptions) {
    for (const value of options[field] ?? []) {
      args.push(flag, value);
    }
  }
  if (options.gone === true) {
    args.push("--gone");
  }
  return args;
}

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

    sessionStart({ target, appJobId, device }: { target: SessionTarget; appJobId: string; device?: string }) {
      const args = ["--target", target, "--app-job", appJobId];
      if (device !== undefined) {
        args.push("--device", device);
      }
      return call<SessionStartResult>("session-start", args, sessionStartTimeoutMs);
    },

    session(sessionId: string, waitSeconds: number) {
      return call<SessionStateResult>(
        "session",
        [sessionId, "--wait-seconds", String(waitSeconds)],
        (waitSeconds + jobCallMarginSeconds) * 1000,
      );
    },

    sessionEnd(sessionId: string) {
      return call<SessionStateResult>("session-end", [sessionId], sessionEndTimeoutMs);
    },

    ui(action: UiAction, sessionId: string, options: UiOptions = {}) {
      return call<UiResult>("ui", buildUiArgs(action, sessionId, options), uiTimeoutMs);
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
