import { InvalidInputError, MacNodeError, MacUnreachableError } from "./errors.ts";
import { requireJobId, requireSessionId } from "./ids.ts";
import { retryWhileMacUnreachable, type MacNode } from "./jobs.ts";
import type {
  SessionStateResult,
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
const idleReleaseAdvice = "A session releases itself after 2 minutes without a call.";

/** Actions that only observe the app, so asking again after an unreachable Mac is safe. */
const readActions: readonly UiAction[] = ["screenshot", "tree", "logs"];

export interface StartSessionRequest {
  target: SessionTarget;
  appJobId: string;
  device?: string;
}

/** The session state after a start, with the first screenshot when the session became active in time. */
export interface StartedSession {
  session_id: string;
  state: SessionStateResult["state"];
  target: SessionTarget;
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

/** Exactly one of id, label or (x and y); returns just that part. With `isRequired` false, no target at all is fine. */
export function requireTarget(input: TargetInput, { isRequired }: { isRequired: boolean }): UiOptions {
  const hasPoint = input.x !== undefined || input.y !== undefined;
  const givenKinds = [input.id !== undefined, input.label !== undefined, hasPoint].filter(Boolean).length;
  if (givenKinds === 0 && !isRequired) {
    return {};
  }
  if (givenKinds !== 1) {
    throw new InvalidInputError("Give exactly one target: id, label, or both x and y");
  }
  if (hasPoint && (input.x === undefined || input.y === undefined)) {
    throw new InvalidInputError("A coordinate target needs both x and y");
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

async function startOnce(node: MacNode, request: StartSessionRequest) {
  try {
    return await node.macRun.sessionStart(request);
  } catch (error) {
    if (error instanceof MacUnreachableError) {
      throw new MacUnreachableError(
        error.reason,
        `Mac unreachable while starting the session (${error.reason}); a session may have started. ${idleReleaseAdvice} Check mac_status before starting again.`,
      );
    }
    throw error;
  }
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
  const message = session.state === "starting"
    ? `${session.message}. Call screenshot shortly to see the app.`
    : session.message;
  return {
    session_id: session.session_id,
    state: session.state,
    target: session.target,
    message,
    ends_at: session.ends_at,
    end_reason: session.end_reason,
  };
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
  try {
    return await attempt();
  } catch (error) {
    if (error instanceof MacUnreachableError) {
      throw new MacUnreachableError(
        error.reason,
        `Mac unreachable during ${action} (${error.reason}); the action may have happened. Take a screenshot to see the app's current state.`,
      );
    }
    throw error;
  }
}

/** Ending twice returns the ended state, so unlike actions this is retried. */
export async function endSession(node: MacNode, sessionId: string): Promise<SessionStateResult> {
  requireSessionId(sessionId);
  try {
    return await retryWhileMacUnreachable(node, { deadlineMs: node.now() + endBudgetMs }, () =>
      node.macRun.sessionEnd(sessionId),
    );
  } catch (error) {
    if (error instanceof MacUnreachableError) {
      throw new MacUnreachableError(
        error.reason,
        `Mac unreachable while ending the session (${error.reason}). ${idleReleaseAdvice}`,
      );
    }
    throw error;
  }
}
