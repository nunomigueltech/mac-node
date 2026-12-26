import { InvalidInputError, MacNodeError, MacUnreachableError } from "./errors.ts";
import { requireJobId, requireSessionId } from "./ids.ts";
import { retryWhileMacUnreachable, type MacNode } from "./jobs.ts";
import type {
  SessionDriver,
  SessionStateResult,
  KeyModifier,
  SessionTarget,
  UiAction,
  UiOptions,
  UiResult,
} from "./mac-run.ts";

/** Whole-call budget for ui_session_start; MCP clients such as Codex time a tool call out after 60 s. */
const startBudgetMs = 45_000;
const maxStartPollWaitSeconds = 10;
const readBudgetMs = 40_000;
const endBudgetMs = 10_000;
const idleReleaseAdvice = "A session releases itself after 2 minutes without a call (a live session after 15).";

/** Actions that only observe the app, so asking again after an unreachable Mac is safe. */
const readActions: readonly UiAction[] = ["screenshot", "tree", "logs"];

export interface StartSessionRequest {
  target: SessionTarget;
  appJobId: string;
  device?: string;
  driver?: SessionDriver;
  fixture?: string;
}

/** The session state after a start, with the first screenshot when the session became active in time. */
export interface StartedSession {
  session_id: string;
  state: SessionStateResult["state"];
  target: SessionTarget;
  driver?: SessionDriver;
  message: string;
  ends_at?: string;
  end_reason?: SessionStateResult["end_reason"];
  screenshot?: UiResult["screenshot"];
}

export interface TargetInput {
  id?: string;
  label?: string;
  x?: number;
  y?: number;
}

/**
 * Exactly one of id, label or (x and y); returns just that part. With `isRequired` false, no target at all is fine.
 * For one end of a drag, `end` prefixes the names in the messages (`from_id`).
 */
export function requireTarget(
  input: TargetInput,
  { isRequired, end }: { isRequired: boolean; end?: "from" | "to" },
): UiOptions {
  const name = (field: string) => (end === undefined ? field : `${end}_${field}`);
  const hasPoint = input.x !== undefined || input.y !== undefined;
  const givenKinds = [input.id !== undefined, input.label !== undefined, hasPoint].filter(Boolean).length;
  if (givenKinds === 0 && !isRequired) {
    return {};
  }
  if (givenKinds !== 1) {
    throw new InvalidInputError(
      `Give exactly one ${end ?? "target"}: ${name("id")}, ${name("label")}, or both ${name("x")} and ${name("y")}`,
    );
  }
  if (hasPoint && (input.x === undefined || input.y === undefined)) {
    throw new InvalidInputError(`A coordinate ${end ?? "target"} needs both ${name("x")} and ${name("y")}`);
  }
  return { id: input.id, label: input.label, x: input.x, y: input.y };
}

export interface SwipeInput {
  direction?: string;
  from_x?: number;
  from_y?: number;
  to_x?: number;
  to_y?: number;
}

/** Either a direction or all four coordinates. */
export function requireSwipeOptions(input: SwipeInput): UiOptions {
  const coordinates = [input.from_x, input.from_y, input.to_x, input.to_y];
  const hasAllCoordinates = coordinates.every((value) => value !== undefined);
  const hasAnyCoordinate = coordinates.some((value) => value !== undefined);
  if (input.direction !== undefined && !hasAnyCoordinate) {
    return { direction: input.direction };
  }
  if (input.direction === undefined && hasAllCoordinates) {
    return { fromX: input.from_x, fromY: input.from_y, toX: input.to_x, toY: input.to_y };
  }
  throw new InvalidInputError("Give either direction, or all of from_x, from_y, to_x and to_y");
}

export interface DragInput {
  from_id?: string;
  from_label?: string;
  from_x?: number;
  from_y?: number;
  to_id?: string;
  to_label?: string;
  to_x?: number;
  to_y?: number;
  modifiers?: KeyModifier[];
  hold_seconds?: number;
}

/** One source and one target, each exactly one of id, label or (x and y). */
export function requireDragOptions(input: DragInput): UiOptions {
  const from = requireTarget({ id: input.from_id, label: input.from_label, x: input.from_x, y: input.from_y }, { isRequired: true, end: "from" });
  const to = requireTarget({ id: input.to_id, label: input.to_label, x: input.to_x, y: input.to_y }, { isRequired: true, end: "to" });
  return {
    fromId: from.id, fromLabel: from.label, fromX: from.x, fromY: from.y,
    toId: to.id, toLabel: to.label, toX: to.x, toY: to.y,
    modifiers: input.modifiers, holdSeconds: input.hold_seconds,
  };
}

/**
 * session-start is not retried: a call that timed out may have started a session, and a second one would hold
 * another resource. After it succeeds, the poll and the first screenshot report problems instead of throwing,
 * because the caller needs the session id to end the session.
 */
export async function startSession(node: MacNode, request: StartSessionRequest): Promise<StartedSession> {
  requireJobId(request.appJobId);
  const deadlineMs = node.now() + startBudgetMs;
  const started = await startOnce(node, request);
  try {
    const session = await waitUntilActiveOrEnded(node, started.session_id, deadlineMs);
    if (session.state !== "active") {
      return describeStart(session);
    }
    const screenshot = await callUi(node, session.session_id, "screenshot", {});
    return { ...describeStart(session), screenshot: screenshot.screenshot };
  } catch (error) {
    if (!(error instanceof MacNodeError)) throw error;
    return {
      session_id: started.session_id,
      state: "starting",
      target: started.target,
      message: `${error.message}. Session ${started.session_id} was started and may be running: call screenshot with it shortly, or ui_session_end to release it. ${idleReleaseAdvice}`,
    };
  }
}

/** Rethrows an unreachable Mac as `Mac unreachable <operation> (<reason>)<advice>`, so the agent knows what state to expect. */
async function explainUnreachable<Result>(call: () => Promise<Result>, operation: string, advice: string): Promise<Result> {
  try {
    return await call();
  } catch (error) {
    if (error instanceof MacUnreachableError) {
      throw new MacUnreachableError(error.reason, `Mac unreachable ${operation} (${error.reason})${advice}`);
    }
    throw error;
  }
}

async function startOnce(node: MacNode, request: StartSessionRequest) {
  return explainUnreachable(
    () => node.macRun.sessionStart(request),
    "while starting the session",
    `; a session may have started. ${idleReleaseAdvice} Check mac_status before starting again.`,
  );
}

async function waitUntilActiveOrEnded(node: MacNode, sessionId: string, deadlineMs: number): Promise<SessionStateResult> {
  for (;;) {
    const secondsLeft = Math.ceil((deadlineMs - node.now()) / 1000);
    const waitSeconds = Math.max(0, Math.min(maxStartPollWaitSeconds, secondsLeft));
    const session = await retryWhileMacUnreachable(node, { deadlineMs }, () => node.macRun.session(sessionId, waitSeconds));
    if (session.state === "active" || session.state === "ended" || secondsLeft <= 0) {
      return session;
    }
  }
}

function describeStart(session: SessionStateResult): StartedSession {
  const message = describeStartMessage(session);
  return {
    session_id: session.session_id,
    state: session.state,
    target: session.target,
    driver: session.driver,
    message,
    ends_at: session.ends_at,
    end_reason: session.end_reason,
  };
}

function describeStartMessage(session: SessionStateResult): string {
  switch (session.state) {
    case "starting":
      return `${session.message}. Call screenshot shortly to see the app.`;
    case "waiting":
      return `Session ${session.session_id} is waiting in line: ${session.message} A subagent's prompt cache expires after 5 minutes, and a session loses its place 120 s after the last poll. If you are a subagent (started by another agent with its Agent tool), run \`mac-test wait-session ${session.session_id} --timeout 270\` in the foreground with a command timeout of 330000 ms; on exit 3 run it again at once, until it exits with another code. Otherwise run \`mac-test wait-session ${session.session_id}\` once as a background command. When it exits 0, call screenshot.`;
    default:
      return session.message;
  }
}

/**
 * Runs one `mac-run ui` call. Reads are retried while the Mac is unreachable; actions are not, because a call
 * that timed out may already have acted on the app.
 */
export async function callUi(node: MacNode, sessionId: string, action: UiAction, options: UiOptions): Promise<UiResult> {
  requireSessionId(sessionId);
  const attempt = () => node.macRun.ui(action, sessionId, options);
  if (readActions.includes(action)) {
    return retryWhileMacUnreachable(node, { deadlineMs: node.now() + readBudgetMs }, attempt);
  }
  return explainUnreachable(
    attempt,
    `during ${action}`,
    "; the action may have happened. Take a screenshot to see the app's current state.",
  );
}

/** Ending twice returns the ended state, so unlike actions this is retried. */
export async function endSession(node: MacNode, sessionId: string): Promise<SessionStateResult> {
  requireSessionId(sessionId);
  return explainUnreachable(
    () => retryWhileMacUnreachable(node, { deadlineMs: node.now() + endBudgetMs }, () => node.macRun.sessionEnd(sessionId)),
    "while ending the session",
    `. ${idleReleaseAdvice}`,
  );
}
