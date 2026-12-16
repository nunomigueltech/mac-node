/** Errors the core reports to the MCP server and the CLI. `code` is the error name agents see. */

export class MacNodeError extends Error {
  readonly code: string;

  constructor(code: string, message: string) {
    super(message);
    this.code = code;
  }
}

/** The path is not under ~/.paseo/worktrees, ~/dev or ~/projects after resolving symlinks. */
export class PathNotAllowedError extends MacNodeError {
  constructor(message: string) {
    super("path_not_allowed", message);
  }
}

/** A job is still running in the workspace, so its sources must not be synced. */
export class WorkspaceBusyError extends MacNodeError {
  readonly jobId: string;

  constructor(jobId: string, message: string) {
    super("workspace_busy", message);
    this.jobId = jobId;
  }
}

/** ssh could not reach the Mac (exit 255) or the call ran past its deadline. Retrying may help. */
export class MacUnreachableError extends MacNodeError {
  /** ssh's last stderr line with file paths removed, or a description of the timeout. */
  readonly reason: string;

  constructor(reason: string, message = `Mac unreachable: ${reason}`) {
    super("mac_unreachable", message);
    this.reason = reason;
  }
}

/** mac-run rejected a value (its exit 65), or the client rejected one before sending it. */
export class InvalidInputError extends MacNodeError {
  constructor(message: string) {
    super("invalid_input", message);
  }
}

/** mac-node-dispatch refused the command (its exit 126). */
export class RefusedError extends MacNodeError {
  constructor(message: string) {
    super("refused", message);
  }
}

/** mac-run exit 75: the desktop or simulator slots are held by someone else, the session is still starting, or another action is running. */
export class MacBusyError extends MacNodeError {
  constructor(message: string) {
    super("mac_busy", message);
  }
}

/** Anything else: mac-run usage errors (a client bug), mac-run internal failures, unexpected output. */
export class InternalError extends MacNodeError {
  constructor(message: string) {
    super("internal", message);
  }
}
