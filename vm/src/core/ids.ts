import { InvalidInputError } from "./errors.ts";

const jobIdPattern = /^\d{8}-\d{6}-[0-9a-f]{6}$/;
const workspaceIdPattern = /^[0-9a-f]{16}$/;

/** Job ids become local folder names, so they are checked before any path is built from them. */
export function requireJobId(value: string): string {
  if (!jobIdPattern.test(value)) {
    throw new InvalidInputError(`"${value}" is not a job id (expected YYYYMMDD-HHMMSS-xxxxxx)`);
  }
  return value;
}

export function requireSessionId(value: string): string {
  if (!jobIdPattern.test(value)) {
    throw new InvalidInputError(`"${value}" is not a session id (expected YYYYMMDD-HHMMSS-xxxxxx)`);
  }
  return value;
}

export function requireJobOrSessionId(value: string): string {
  if (!jobIdPattern.test(value)) {
    throw new InvalidInputError(`"${value}" is not a job id or session id (expected YYYYMMDD-HHMMSS-xxxxxx)`);
  }
  return value;
}

export function requireWorkspaceId(value: string): string {
  if (!workspaceIdPattern.test(value)) {
    throw new InvalidInputError(`"${value}" is not a workspace id (expected 16 lowercase hex digits)`);
  }
  return value;
}
