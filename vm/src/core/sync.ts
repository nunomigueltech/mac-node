import * as path from "node:path";
import { InternalError, InvalidInputError } from "./errors.ts";
import { requireJobId, requireWorkspaceId } from "./ids.ts";
import { macHost } from "./remote.ts";
import { isInsideOrEqual } from "./source-path.ts";

const uploadTargetPattern = /^[0-9a-f]{16}\/src\/$/;

/** Never uploaded: credentials, git internals, and build output that the Mac produces itself. */
export const syncSkipPatterns = [
  ".git",
  ".claude/worktrees",
  ".env*",
  "*.pem",
  "*.p12",
  "*.key",
  "id_*",
  "DerivedData",
  ".build",
  "build/",
  "node_modules",
];

export type RsyncOutcome = "success" | "unreachable" | "failed";

const rsyncPartialTransferExit = 24;
const rsyncUnreachableExits = [10, 12, 30, 35, 255];

interface UploadRequest {
  remoteShell: string[];
  sourceRoot: string;
  /** mac-run's `src_path`: `<workspace_id>/src/`. */
  srcPath: string;
}

interface DownloadRequest {
  remoteShell: string[];
  workspaceId: string;
  jobId: string;
  destination: string;
}

/** `--delete` applies only inside the workspace's src folder; excluded paths are neither sent nor deleted. */
export function buildUploadArgv({ remoteShell, sourceRoot, srcPath }: UploadRequest): string[] {
  if (!uploadTargetPattern.test(srcPath)) {
    throw new InternalError(`mac-run returned src_path "${srcPath}", expected <16 hex digits>/src/`);
  }
  return [
    "rsync",
    "-a",
    "--delete",
    "--timeout=60",
    "-e",
    remoteShell.join(" "),
    ...syncSkipPatterns.map((pattern) => `--exclude=${pattern}`),
    `${sourceRoot}/`,
    `${macHost}:${srcPath}`,
  ];
}

export function buildDownloadArgv({ remoteShell, workspaceId, jobId, destination }: DownloadRequest): string[] {
  const resultsPath = `${requireWorkspaceId(workspaceId)}/results/${requireJobId(jobId)}/`;
  return [
    "rsync",
    "-a",
    "--timeout=60",
    "-e",
    remoteShell.join(" "),
    "--exclude=*.xcresult",
    `${macHost}:${resultsPath}`,
    `${destination}/`,
  ];
}

export function classifyRsyncExit(exitCode: number | null, timedOut: boolean): RsyncOutcome {
  if (timedOut || exitCode === null || rsyncUnreachableExits.includes(exitCode)) {
    return "unreachable";
  }
  return exitCode === 0 || exitCode === rsyncPartialTransferExit ? "success" : "failed";
}

export function resultsRootFromEnvironment(env: Record<string, string | undefined>, home: string): string {
  const configuredRoot = env.MAC_TEST_RESULTS_DIR;
  if (configuredRoot === undefined || configuredRoot === "") {
    return path.join(home, "screenshots", "mac-test");
  }
  if (!path.isAbsolute(configuredRoot)) {
    throw new InvalidInputError(`MAC_TEST_RESULTS_DIR "${configuredRoot}" must be an absolute path`);
  }
  return configuredRoot;
}

export function localResultsDirectory(resultsRoot: string, workspaceId: string, jobId: string): string {
  return path.join(resultsRoot, requireWorkspaceId(workspaceId), requireJobId(jobId));
}

/** The absolute path of `relativePath` below `directory`, or undefined when it would escape. */
export function resolveInsideDirectory(directory: string, relativePath: string): string | undefined {
  const resolved = path.resolve(directory, relativePath);
  return isInsideOrEqual(directory, resolved) ? resolved : undefined;
}
