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
export type Platform = "macos" | "ios-sim" | "mac-catalyst";
export type TestKind = "package" | "unit" | "ui" | "hidden-ui" | "all";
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
  /** Things that did not fail the job but need attention, such as windows the UI tests left open; absent when none. */
  warnings?: string[];
}

export interface ResultsResult {
  job_id: string;
  workspace_id: string;
  state: JobState;
  outcome?: JobOutcome;
  exit_code?: number;
  /** The job's final message; for an `error` job it says why, for example a system dialog on the Mac's desktop. Absent from an older `mac-run`. */
  message?: string;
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
  /** The jobs and UI sessions waiting for this resource, next first. Missing from a mac-run older than the lock line. */
  waiting?: { job_id?: string; session_id?: string; client: ClientName; submitted_at: string }[];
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

export type SessionTarget = "desktop" | "ios" | "live";

/** What a caller may ask for: `mac` is an accepted alias of `desktop`. */
export type RequestedTarget = SessionTarget | "mac";

/** What carries out the UI actions of a macOS session. */
export type SessionDriver = "xctest" | "macui";
export type SessionState = "starting" | "waiting" | "active" | "ending" | "ended";
export type SessionEndReason = "ended_by_client" | "idle" | "time_limit" | "start_failed" | "keeper_died" | "app_exited";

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
  /** Present for macOS sessions. */
  driver?: SessionDriver;
  resource?: string;
  app: { path: string; bundle_id: string; executable_name: string; pid?: number };
  simulator?: { udid: string; name: string; model: string };
  home_generation?: number;
  /** The locks a waiting session waits for. */
  waiting_for?: string[];
  /** Something to tell the user, set at the session's start: a macOS change, or menus that are stand-ins. */
  note?: string;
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
  /** The mouse cursor in a live app's picture: its NSCursor name, "custom" or "hidden". */
  cursor?: string;
}

export type UiAction =
  | "launch" | "terminate" | "reset" | "screenshot" | "tree" | "logs" | "tap" | "type" | "key" | "drag" | "scroll"
  | "swipe" | "wait-for" | "menu-select" | "hover" | "menu-list" | "audit" | "window-resize" | "open-url" | "set-location" | "push" | "grant"
  | "device" | "appearance";

/** What `mac-run ui` prints: the action's own result fields (tree, logs, ...) plus a screenshot for most actions. */
export interface UiResult {
  session_id: string;
  action: UiAction;
  /** A live app started again: whether it has the data it had before. */
  data?: "kept" | "new";
  note?: string;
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
  button?: "left" | "right";
  count?: number;
  text?: string;
  key?: string;
  modifiers?: KeyModifier[];
  direction?: string;
  amount?: number;
  fromId?: string;
  fromLabel?: string;
  fromX?: number;
  fromY?: number;
  toId?: string;
  toLabel?: string;
  toX?: number;
  toY?: number;
  holdSeconds?: number;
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
  action?: string;
  mode?: string;
  args?: string[];
  keyboardNavigation?: boolean;
  maxDepth?: number;
  maxBytes?: number;
}

export interface WorkspaceSummary {
  workspace_id: string;
  source_path: string;
  client: ClientName;
  branch?: string;
  last_used_at: string;
}

export type GcSchedule = "regular" | "nightly" | "weekly";

export interface GcAction {
  rule: string;
  /** Relative to the mac-test root on the Mac, or to the stage root when `root` is "stage". */
  path: string;
  /** "stage" is the test stages on the Mac's internal disk; older mac-run versions leave `root` out for "mac-test". */
  root?: "mac-test" | "stage";
  bytes: number;
  action: "delete" | "skip";
  reason: string;
}

/** Sizes of folders that gc only reports on; `path` is absolute on the Mac. */
export interface GcReport {
  name: string;
  path: string;
  bytes: number;
  count: number;
}

export interface GcResult {
  dry_run: boolean;
  schedule: GcSchedule;
  free_bytes_before: number;
  /** An estimate in a dry run. */
  free_bytes_after: number;
  actions: GcAction[];
  reports: GcReport[];
}

export interface DrainResult {
  draining: boolean;
  running_jobs: string[];
  active_sessions: string[];
  safe_to_restart: boolean;
}

export interface ReapResult {
  sessions_ended: string[];
  simulator_copies_removed: string[];
}

export type DoctorStatus = "pass" | "warn" | "fail" | "skip";

export interface DoctorCheck {
  name: string;
  status: DoctorStatus;
  detail: string;
  /** Empty when the check passed. */
  fix: string;
}

export interface DoctorResult {
  checks: DoctorCheck[];
}

export interface GcRequest {
  isDryRun: boolean;
  /** Omitted for the regular rules. */
  schedule?: Exclude<GcSchedule, "regular">;
  goneWorkspaceIds: string[];
}

export interface StatusResult {
  resources: ResourceStatus[];
  jobs: QueuedJob[];
  sessions: ActiveSession[];
  disk_free_bytes: number;
  xcode_version: string | null;
  wifi: WifiStatus | null;
  memory_pressure: MemoryPressure | null;
  /** Missing from a mac-run older than the test stage. */
  internal_disk_free_bytes?: number;
  stage_bytes?: number;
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
  testTimeoutSeconds?: number;
  clean?: boolean;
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
/** mac-run gives the copy's audit 70 s. */
const auditTimeoutMs = 90_000;
/** Deleting many gigabytes can take minutes. */
const gcTimeoutMs = 10 * 60_000;
const drainTimeoutMs = 40_000;
const reapTimeoutMs = 60_000;
const doctorTimeoutMs = 2 * 60_000;
/** Interactive checks wait for the owner to approve permission prompts. */
const interactiveDoctorTimeoutMs = 10 * 60_000;
/** How much longer than its remote wait a `job` call may take before it counts as unreachable. */
export const jobCallMarginSeconds = 15;

/** The array fields repeat a singular flag; every other field is the kebab-case form of its name. */
const repeatedUiFlags: Partial<Record<keyof UiOptions, string>> = {
  modifiers: "--modifier",
  items: "--item",
  args: "--arg",
};

function toKebabFlag(field: string): string {
  return `--${field.replace(/[A-Z]/g, (letter) => `-${letter.toLowerCase()}`)}`;
}

function buildUiArgs(action: UiAction, sessionId: string, options: UiOptions): string[] {
  const args: string[] = [action, "--session", sessionId];
  for (const [field, value] of Object.entries(options)) {
    const repeatedFlag = repeatedUiFlags[field as keyof UiOptions];
    if (value === undefined) {
      continue;
    }
    if (repeatedFlag !== undefined) {
      for (const item of value as string[]) {
        args.push(repeatedFlag, item);
      }
    } else if (field === "gone") {
      if (value === true) args.push("--gone");
    } else {
      args.push(toKebabFlag(field), String(value));
    }
  }
  return args;
}

/** mac-run calls the desktop target `mac`; agents only ever see `desktop`. */
function toWireTarget(target: RequestedTarget): "mac" | "ios" | "live" {
  return target === "desktop" ? "mac" : target;
}

function fromWireTarget<Result extends { target: SessionTarget }>(result: Result): Result {
  return (result.target as string) === "mac" ? { ...result, target: "desktop" } : result;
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
      if (request.testTimeoutSeconds !== undefined) {
        args.push("--test-timeout", String(request.testTimeoutSeconds));
      }
      if (request.clean) {
        args.push("--clean");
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

    async status() {
      const status = await call<StatusResult>("status", [], statusTimeoutMs);
      return { ...status, sessions: status.sessions.map(fromWireTarget) };
    },

    workspaces() {
      return call<{ workspaces: WorkspaceSummary[] }>("workspaces", [], quickCallTimeoutMs);
    },

    gc({ isDryRun, schedule, goneWorkspaceIds }: GcRequest) {
      const args: string[] = [];
      if (isDryRun) {
        args.push("--dry-run");
      }
      if (schedule !== undefined) {
        args.push(`--${schedule}`);
      }
      for (const workspaceId of goneWorkspaceIds) {
        args.push("--gone-workspace", workspaceId);
      }
      return call<GcResult>("gc", args, gcTimeoutMs);
    },

    drain({ isResume }: { isResume: boolean }) {
      return call<DrainResult>("drain", isResume ? ["--resume"] : [], drainTimeoutMs);
    },

    reap() {
      return call<ReapResult>("reap", [], reapTimeoutMs);
    },

    doctor({ isInteractive }: { isInteractive: boolean }) {
      return call<DoctorResult>(
        "doctor",
        isInteractive ? ["--interactive"] : [],
        isInteractive ? interactiveDoctorTimeoutMs : doctorTimeoutMs,
      );
    },

    sessionStart({ target, appJobId, device, driver, fixture, keyboardNavigation }: {
      target: RequestedTarget;
      appJobId: string;
      device?: string;
      driver?: SessionDriver;
      fixture?: string;
      keyboardNavigation?: boolean;
    }) {
      const args = ["--target", toWireTarget(target), "--app-job", appJobId];
      if (device !== undefined) {
        args.push("--device", device);
      }
      if (driver !== undefined) {
        args.push("--driver", driver);
      }
      if (fixture !== undefined) {
        args.push("--fixture", fixture);
      }
      if (keyboardNavigation !== undefined) {
        args.push("--keyboard-navigation", String(keyboardNavigation));
      }
      return call<SessionStartResult>("session-start", args, sessionStartTimeoutMs).then(fromWireTarget);
    },

    session(sessionId: string, waitSeconds: number) {
      return call<SessionStateResult>(
        "session",
        [sessionId, "--wait-seconds", String(waitSeconds)],
        (waitSeconds + jobCallMarginSeconds) * 1000,
      ).then(fromWireTarget);
    },

    sessionEnd(sessionId: string) {
      return call<SessionStateResult>("session-end", [sessionId], sessionEndTimeoutMs).then(fromWireTarget);
    },

    ui(action: UiAction, sessionId: string, options: UiOptions = {}) {
      const timeoutMs = action === "audit" ? auditTimeoutMs : uiTimeoutMs;
      return call<UiResult>("ui", buildUiArgs(action, sessionId, options), timeoutMs);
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
