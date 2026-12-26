import { InvalidInputError } from "./errors.ts";

const jobIdPattern = /^\d{8}-\d{6}-[0-9a-f]{6}$/;
const workspaceIdPattern = /^[0-9a-f]{16}$/;

function requireMacId(value: string, expected: string): string {
  if (!jobIdPattern.test(value)) {
    throw new InvalidInputError(`"${value}" is not a ${expected} (expected YYYYMMDD-HHMMSS-xxxxxx)`);
  }
  return value;
}

/** Job ids become local folder names, so they are checked before any path is built from them. */
export function requireJobId(value: string): string {
  return requireMacId(value, "job id");
}

export function requireSessionId(value: string): string {
  return requireMacId(value, "session id");
}

export function requireJobOrSessionId(value: string): string {
  return requireMacId(value, "job id or session id");
}

export function requireWorkspaceId(value: string): string {
  if (!workspaceIdPattern.test(value)) {
    throw new InvalidInputError(`"${value}" is not a workspace id (expected 16 lowercase hex digits)`);
  }
  return value;
}
