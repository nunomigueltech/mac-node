import { InvalidInputError, MacUnreachableError } from "./errors.ts";
import { requireJobOrSessionId } from "./ids.ts";
import { fetchResults, retryWhileMacUnreachable, type FetchedResults, type MacNode } from "./jobs.ts";
import { isTerminalState, type JobResult, type SessionStateResult } from "./mac-run.ts";
import { appendSessionNote } from "./sessions.ts";

/** Clients whose tool calls are known to last more than 5 minutes; any other may time a call out after 60 s. */
const longCallClients: readonly string[] = ["claude-code", "codex-mcp-client"];
const maxJobPollWaitSeconds = 30;
/** `mac-run session` answers early only on a change during the call, so one made between two polls is seen this much later. */
const maxSessionPollWaitSeconds = 10;

export interface WaitLimits {
  /** How long one call waits for a job or session to end. */
  stepMs: number;
  /** How much longer it may take to fetch the results of the finished jobs. */
  resultsMs: number;
}

export function waitLimitsFor(clientName: string | undefined): WaitLimits {
  return clientName !== undefined && longCallClients.includes(clientName)
    ? { stepMs: 240_000, resultsMs: 25_000 }
    : { stepMs: 40_000, resultsMs: 12_000 };
}

export interface WaitItem {
  id: string;
  /** Absent while the Mac has not answered for this id. */
  kind?: "job" | "session";
  /** True when there is nothing left to wait for: the job ended, or the session is active or ended. */
  done: boolean;
  state: string;
  message: string;
  outcome?: JobResult["outcome"];
  target?: SessionStateResult["target"];
  ends_at?: string;
  end_reason?: SessionStateResult["end_reason"];
}

function describeJob(job: JobResult): WaitItem {
  return {
    id: job.job_id,
    kind: "job",
    done: isTerminalState(job.state),
    state: job.state,
    message: job.message,
    outcome: job.outcome,
  };
}

function describeSession(session: SessionStateResult): WaitItem {
  const isActive = session.state === "active";
  return {
    id: session.session_id,
    kind: "session",
    done: isActive || session.state === "ended",
    state: session.state,
    message: appendSessionNote(
      isActive ? "The session is active: call screenshot with it now. It ends if it gets no call." : session.message,
      session,
    ),
    target: session.target,
    ends_at: session.ends_at,
    end_reason: session.end_reason,
  };
}

/** Job ids and session ids look alike, so an id of unknown kind is asked for as a job first, then as a session. */
async function pollItem(node: MacNode, id: string, waitSeconds: number, kind: WaitItem["kind"]): Promise<WaitItem> {
  if (kind !== "session") {
    try {
      return describeJob(await node.macRun.job(id, { waitSeconds, logOffset: 0, maxLogBytes: 1 }));
    } catch (error) {
      if (kind === "job" || !(error instanceof InvalidInputError)) throw error;
    }
  }
  try {
    return describeSession(await node.macRun.session(id, waitSeconds));
  } catch (error) {
    if (!(error instanceof InvalidInputError)) throw error;
    throw new InvalidInputError(`"${id}" is neither a job nor a UI session on the Mac`);
  }
}

interface Watch {
  deadlineMs: number;
  stopped: AbortSignal;
  onAnswer: (item: WaitItem) => void;
  onUnreachable: (error: MacUnreachableError) => void;
}

/** Polls one id until it is done, the deadline passes or `stopped` aborts. The first poll does not wait. */
async function watchItem(node: MacNode, id: string, { deadlineMs, stopped, onAnswer, onUnreachable }: Watch): Promise<void> {
  const stoppableNode: MacNode = { ...node, sleep: (ms) => node.sleep(ms, stopped) };
  let item: WaitItem | undefined;
  try {
    do {
      item = await retryWhileMacUnreachable(stoppableNode, { deadlineMs, onUnreachable }, () => {
        stopped.throwIfAborted();
        const secondsLeft = Math.max(0, Math.ceil((deadlineMs - node.now()) / 1000));
        const maxWaitSeconds = item?.kind === "session" ? maxSessionPollWaitSeconds : maxJobPollWaitSeconds;
        const waitSeconds = item === undefined ? 0 : Math.min(maxWaitSeconds, secondsLeft);
        return pollItem(node, id, waitSeconds, item?.kind);
      });
      onAnswer(item);
    } while (!item.done && !stopped.aborted && node.now() < deadlineMs);
  } catch (error) {
    if (!stopped.aborted && !(error instanceof MacUnreachableError)) throw error;
  }
}

/** What is known about an id when the wait ends; `unreachableReason` is set when its latest poll failed. */
function describeLatest(id: string, item: WaitItem | undefined, unreachableReason: string | undefined): WaitItem {
  if (item === undefined) {
    return unreachableReason === undefined
      ? { id, done: false, state: "unknown", message: "No answer for this id yet." }
      : { id, done: false, state: "unreachable_retrying", message: `Mac unreachable (${unreachableReason}); retrying.` };
  }
  if (unreachableReason === undefined) return item;
  return { ...item, message: `Mac unreachable (${unreachableReason}), so this is the last known state. ${item.message}` };
}

/**
 * Waits until at least one of the ids is done, for at most `stepMs`, also when a poll hangs. Waiting sessions keep
 * their place in line, because every poll of them counts. Aborting `signal` stops the polling; nothing is cancelled.
 */
export async function waitForAny(
  node: MacNode,
  ids: readonly string[],
  { stepMs, signal }: { stepMs: number; signal: AbortSignal },
): Promise<WaitItem[]> {
  const uniqueIds = [...new Set(ids)];
  uniqueIds.forEach(requireJobOrSessionId);
  const stop = new AbortController();
  const stopped = AbortSignal.any([signal, stop.signal]);
  const itemsById = new Map<string, WaitItem>();
  const unreachableReasonById = new Map<string, string>();
  const oneIsDone = Promise.withResolvers<void>();

  const watches = uniqueIds.map((id) =>
    watchItem(node, id, {
      deadlineMs: node.now() + stepMs,
      stopped,
      onAnswer: (item) => {
        itemsById.set(id, item);
        unreachableReasonById.delete(id);
        if (item.done) oneIsDone.resolve();
      },
      onUnreachable: (error) => unreachableReasonById.set(id, error.reason),
    }),
  );
  try {
    await Promise.race([oneIsDone.promise, Promise.all(watches), node.sleep(stepMs, stopped)]);
  } finally {
    stop.abort();
  }

  return uniqueIds.map((id) => describeLatest(id, itemsById.get(id), unreachableReasonById.get(id)));
}

export type ResultsFetch = { fetched: FetchedResults } | { pendingReason: string };

/**
 * The results of a finished job, or why they are not there: the fetch failed, did not end within `budgetMs`, or
 * `signal` aborted. It never throws, so one job's fetch cannot lose another's. A download still running then is
 * killed when the budget ends.
 */
export async function fetchResultsWithin(
  node: MacNode,
  jobId: string,
  { budgetMs, signal }: { budgetMs: number; signal: AbortSignal },
): Promise<ResultsFetch> {
  const deadlineMs = node.now() + budgetMs;
  const stop = new AbortController();
  const fetched = fetchResults(node, jobId, { deadlineMs, downloadDeadlineMs: deadlineMs }).then(
    (results) => ({ fetched: results }),
    (error: unknown) => ({ pendingReason: error instanceof Error ? error.message : String(error) }),
  );
  try {
    const gaveUp = node
      .sleep(budgetMs, AbortSignal.any([signal, stop.signal]))
      .then(() => ({ pendingReason: `not fetched within ${budgetMs / 1000} s` }));
    return await Promise.race([fetched, gaveUp]);
  } finally {
    stop.abort();
  }
}
