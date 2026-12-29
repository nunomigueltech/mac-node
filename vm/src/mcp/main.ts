#!/usr/bin/env node
import { McpServer, type ServerContext } from "@modelcontextprotocol/server";
import { StdioServerTransport } from "@modelcontextprotocol/server/stdio";
import * as z from "zod";
import { MacUnreachableError } from "../core/errors.ts";
import {
  cancelJob,
  createMacNodeFromEnvironment,
  fetchResults,
  pollJob,
  readMacStatus,
  startJob,
  type MacNode,
  type StartJobRequest,
} from "../core/jobs.ts";
import { runCleanup } from "../core/maintenance.ts";
import { jobCallMarginSeconds, type JobState } from "../core/mac-run.ts";
import { fetchResultsWithin, waitForAny, waitLimitsFor } from "../core/wait.ts";
import { describeResults, readPreviewImages, respondTo, toolSuccess, type JobResultsOutput } from "./results.ts";
import { registerUiTools } from "./ui-tools.ts";

const startCallBudgetMs = 60_000;
const finishCallBudgetMs = 50_000;
const gcCallBudgetMs = 40_000;
/** MCP clients such as Codex time a tool call out after 60 s; the wait plus the job call margin must stay below that. */
const maxEffectiveWaitSeconds = 40;
const maxLogBytesPerPoll = 16384;
/** mac-run's smallest accepted --max-log-bytes; a poll that does not return the log asks for one byte. */
const minLogBytesPerPoll = 1;

const pathDescription =
  "Absolute path of a folder under ~/.paseo/worktrees, ~/dev or ~/projects. The whole git repository containing it is synced to the Mac; the folder is the project or package directory to build or test.";

const followJobAdvice = "then call mac_wait with it, and again while the result has next. Never use sleep, mac_job or screenshot to wait.";
const retryAdvice =
  'If the result says the Mac is unreachable or the workspace is busy, that is not a build or test failure: wait and retry, or do other work. Jobs keep running on the Mac if the connection drops.';

const platformSchema = z.enum(["macos", "ios-sim", "mac-catalyst"]);
const jobIdSchema = z.string().describe("The job_id returned by mac_build or mac_test.");

const startJobShape = {
  path: z.string().describe(pathDescription),
  platform: platformSchema.describe("macos builds for the Mac itself; ios-sim builds for the iOS simulator; mac-catalyst builds the app's iOS code as a light copy for a live session, which is not an iPhone (mac_build only; Apple's simulator is the final check)."),
  scheme: z.string().optional().describe("Xcode scheme; omit to let the Mac choose."),
  device: z.string().optional().describe("ios-sim only: \"iphone\" (default) or \"ipad\" for the standard simulators, or any simulator model name the Mac supports, e.g. \"iPhone 16e\". Each run gets its own copy of the device, deleted afterwards."),
  clean: z.boolean().optional().describe("Default false. Removes this workspace's DerivedData on the Mac before the job builds, for when stale build products break a build. It forces a full rebuild, so it is not for routine runs."),
};

interface PollMemory {
  logOffset: number;
  lastKnownState?: JobState;
  unreachableSince?: string;
}

export function createMacNodeServer(node: MacNode): McpServer {
  const server = new McpServer({ name: "mac-node-mcp", version: "0.0.0" });
  const pollMemoryByJobId = new Map<string, PollMemory>();
  server.server.oninitialized = () =>
    console.error(`mac-node-mcp: client ${JSON.stringify(server.server.getClientVersion()?.name ?? "unknown")}`);

  server.registerTool(
    "mac_status",
    {
      description: `Shows whether the Mac mini build node is reachable, its resources (simulator, UI-test lock), queued and running jobs, free disk space, Xcode version, Wi-Fi signal and memory pressure. If the Mac is unreachable this returns reachable: false with a reason (not an error): wait and retry, or do other work. ${retryAdvice}`,
      inputSchema: z.object({}),
    },
    respondTo(async () => {
      try {
        const status = await readMacStatus(node);
        return {
          reachable: true,
          resources: status.resources,
          queue_length: status.jobs.length,
          jobs: status.jobs,
          sessions: status.sessions,
          disk_free_bytes: status.disk_free_bytes,
          xcode_version: status.xcode_version,
          wifi: status.wifi,
          memory_pressure: status.memory_pressure,
          internal_disk_free_bytes: status.internal_disk_free_bytes,
          stage_bytes: status.stage_bytes,
        };
      } catch (error) {
        if (error instanceof MacUnreachableError) return { reachable: false, reason: error.reason };
        throw error;
      }
    }),
  );

  async function startJobOnMac(request: StartJobRequest) {
    const submitted = await startJob(node, request, { deadlineMs: node.now() + startCallBudgetMs });
    return { job_id: submitted.job_id, workspace_id: submitted.workspace_id, state: submitted.state };
  }

  server.registerTool(
    "mac_build",
    {
      description: `Syncs the project to the Mac mini and starts a build there. Returns a job_id immediately; ${followJobAdvice} ${retryAdvice}`,
      inputSchema: z.object(startJobShape),
    },
    respondTo(({ path, platform, scheme, device, clean }) => startJobOnMac({ path, action: "build", platform, scheme, device, clean })),
  );

  server.registerTool(
    "mac_test",
    {
      description: `Syncs the project to the Mac mini and starts its tests there. kind selects package (swift test), unit, ui, hidden-ui or all; only optionally restricts the run to the named tests. hidden-ui runs the UI tests against hidden copies of the app, several at once and without waiting for the desktop (macOS, Carrel Writer only), and a test that fails as not supported there has to run with kind ui. Returns a job_id immediately; ${followJobAdvice} ${retryAdvice}`,
      inputSchema: z.object({
        ...startJobShape,
        kind: z.enum(["package", "unit", "ui", "hidden-ui", "all"]).describe("Which tests to run. ui and all take the Mac desktop, one job at a time; for Carrel Writer use hidden-ui for the screens you are changing."),
        only: z.array(z.string()).optional().describe("Test identifiers to run instead of the whole kind."),
        test_timeout_seconds: z.number().int().min(1).max(600).optional().describe("ui, hidden-ui and all only: the time limit of each UI test in seconds, default 300; a test that runs longer fails by name."),
      }),
    },
    respondTo(({ path, kind, platform, scheme, device, only, test_timeout_seconds, clean }) =>
      startJobOnMac({ path, action: "test", kind, platform, scheme, device, only, testTimeoutSeconds: test_timeout_seconds, clean }),
    ),
  );

  server.registerTool(
    "mac_job",
    {
      description: `Shows one job's state and log. To wait for a job to end, use mac_wait, not this tool. Waits up to wait_seconds (default 30, 0 to 60; waits above ${maxEffectiveWaitSeconds} are shortened to ${maxEffectiveWaitSeconds} so the call returns within about ${maxEffectiveWaitSeconds + jobCallMarginSeconds} s) for a job to change, then returns its state, message, outcome and timestamps. The log is left out unless include_log is true; then it returns the new log text since the last call with include_log true for this job. Ask for the log when a job fails or to follow its progress; do not ask on every poll, it fills your context. state unreachable_retrying means the connection to the Mac dropped: the job keeps running there. ${retryAdvice}`,
      inputSchema: z.object({
        job_id: jobIdSchema,
        wait_seconds: z.number().int().min(0).max(60).default(30).describe("How long to wait for a change before returning."),
        include_log: z.boolean().default(false).describe("Return the new log text since the last call with include_log true. Default false: no log."),
      }),
    },
    respondTo(async ({ job_id: jobId, wait_seconds: waitSeconds, include_log: includeLog }) => {
      const memory = pollMemoryByJobId.get(jobId) ?? { logOffset: 0 };
      pollMemoryByJobId.set(jobId, memory);
      const effectiveWaitSeconds = Math.min(waitSeconds, maxEffectiveWaitSeconds);
      try {
        const job = await pollJob(
          node,
          jobId,
          { waitSeconds: effectiveWaitSeconds, logOffset: memory.logOffset, maxLogBytes: includeLog ? maxLogBytesPerPoll : minLogBytesPerPoll },
          {
            deadlineMs: node.now() + (effectiveWaitSeconds + jobCallMarginSeconds) * 1000,
            onUnreachable: () => (memory.unreachableSince ??= new Date(node.now()).toISOString()),
          },
        );
        if (includeLog) memory.logOffset = job.log_offset;
        memory.lastKnownState = job.state;
        memory.unreachableSince = undefined;
        return {
          job_id: job.job_id,
          state: job.state,
          message: job.message,
          updated_at: job.updated_at,
          outcome: job.outcome,
          exit_code: job.exit_code,
          ...(includeLog && { log: job.log, log_truncated: job.log_truncated }),
        };
      } catch (error) {
        if (!(error instanceof MacUnreachableError)) throw error;
        memory.unreachableSince ??= new Date(node.now()).toISOString();
        return {
          job_id: jobId,
          state: "unreachable_retrying",
          message: `Mac unreachable since ${memory.unreachableSince} (${error.reason}); retrying. The job keeps running on the Mac.`,
          last_known_state: memory.lastKnownState,
          unreachable_since: memory.unreachableSince,
          ...(includeLog && { log: "", log_truncated: false }),
        };
      }
    }),
  );

  server.registerTool(
    "mac_results",
    {
      description: `Returns the results of a finished, failed or cancelled job: outcome, message (the job's final message, which says why a job ended with an error), a summary (test counts, failures with file and line, build errors, log excerpt, and warnings such as windows a UI test left open on the Mac) and failure_screenshots. Screenshots are returned as absolute local file paths (often .mp4 screen recordings for UI tests); open image files with your file-reading tool. For UI test failures, small JPEG previews of up to 4 failure screenshots (the last frame of a recording) are attached inline as images; their paths are in failure_previews. ${retryAdvice}`,
      inputSchema: z.object({ job_id: jobIdSchema }),
    },
    respondTo(
      async ({ job_id: jobId }) => describeResults(await fetchResults(node, jobId, { deadlineMs: node.now() + finishCallBudgetMs })),
      async (output) => toolSuccess(output, await readPreviewImages(output)),
    ),
  );

  async function waitAndReport(ids: string[], signal: AbortSignal) {
    const startedMs = node.now();
    const { stepMs, resultsMs } = waitLimitsFor(server.server.getClientVersion()?.name);
    const waited = await waitForAny(node, ids, { stepMs, signal });
    const finishedResults: JobResultsOutput[] = [];
    const items = await Promise.all(
      waited.map(async (item) => {
        if (item.kind !== "job" || !item.done || signal.aborted) return item;
        const attempt = await fetchResultsWithin(node, item.id, { budgetMs: resultsMs, signal });
        if ("pendingReason" in attempt) {
          const message = `${item.message}. The results are not downloaded (${attempt.pendingReason}): call mac_results.`;
          return { ...item, results_pending: true, message };
        }
        const results = describeResults(attempt.fetched);
        finishedResults.push(results);
        return { id: item.id, kind: item.kind, done: true, ...results };
      }),
    );
    const openIds = items.filter((item) => !item.done).map((item) => item.id);
    return {
      waited_seconds: Math.round((node.now() - startedMs) / 1000),
      items,
      ...(openIds.length > 0 && { next: openIds }),
      finishedResults,
    };
  }

  server.registerTool(
    "mac_wait",
    {
      description: "Waits for Mac jobs or queued UI sessions: returns as soon as one ends (or a session becomes active), or after one step. While the result has next, call it again with those ids. Use it after mac_build, mac_test, or a session that is waiting; never use sleep, mac_job or screenshot to wait. A finished job's item carries everything mac_results returns.",
      inputSchema: z.object({
        ids: z.array(z.string()).min(1).max(4).describe("Job ids from mac_build or mac_test, and/or session ids from ui_session_start."),
      }),
      annotations: { readOnlyHint: true, openWorldHint: false },
    },
    respondTo(
      async ({ ids }, context: ServerContext) => waitAndReport(ids, context.mcpReq.signal),
      async ({ finishedResults, ...output }) =>
        toolSuccess(output, (await Promise.all(finishedResults.map(readPreviewImages))).flat()),
    ),
  );

  server.registerTool(
    "mac_cancel",
    {
      description: `Cancels a queued or running job on the Mac and returns its resulting state. ${retryAdvice}`,
      inputSchema: z.object({ job_id: jobIdSchema }),
    },
    respondTo(({ job_id: jobId }) => cancelJob(node, jobId, { deadlineMs: node.now() + finishCallBudgetMs })),
  );

  server.registerTool(
    "mac_gc",
    {
      description: `Runs the regular cleanup rules on the Mac (workspaces of deleted worktrees or unused for 7 days, old results, build folders when disk space is low, old job records) and returns each action with its rule, path, size and reason; keep dry_run true to only list what would be deleted. ${retryAdvice}`,
      inputSchema: z.object({
        dry_run: z.boolean().default(true).describe("When true (the default) nothing is deleted."),
      }),
    },
    respondTo(async ({ dry_run: isDryRun }) => {
      const report = await runCleanup(node, { isDryRun }, { deadlineMs: node.now() + gcCallBudgetMs });
      return { ...report.gc, gone_workspace_ids: report.goneWorkspaceIds, warnings: report.warnings };
    }),
  );

  registerUiTools(server, node);
  return server;
}

async function runStdioServer(): Promise<void> {
  let node: MacNode;
  try {
    node = createMacNodeFromEnvironment();
  } catch (error) {
    console.error(error instanceof Error ? error.message : String(error));
    process.exit(1);
  }
  await createMacNodeServer(node).connect(new StdioServerTransport());
}

if (import.meta.main) {
  await runStdioServer();
}
