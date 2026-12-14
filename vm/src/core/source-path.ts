import { execFile } from "node:child_process";
import * as fs from "node:fs/promises";
import * as os from "node:os";
import * as path from "node:path";
import { promisify } from "node:util";
import { InvalidInputError, PathNotAllowedError } from "./errors.ts";

const execFileAsync = promisify(execFile);

export interface SyncTarget {
  /** The folder that is uploaded: the git repository containing the path, or the path itself. */
  sourceRoot: string;
  /** The requested path relative to sourceRoot, when it is a subfolder. */
  subdir: string | undefined;
  branch: string | undefined;
}

/** The only places sources may be synced from. The first entry holds one folder per workspace. */
export function allowedRoots(home: string): string[] {
  return [path.join(home, ".paseo", "worktrees"), path.join(home, "dev"), path.join(home, "projects")];
}

/** True when `candidate` is `directory` or lies below it, compared per path component. */
export function isInsideOrEqual(directory: string, candidate: string): boolean {
  const relative = path.relative(directory, candidate);
  const isOutside = relative === ".." || relative.startsWith(`..${path.sep}`) || path.isAbsolute(relative);
  return !isOutside;
}

export async function resolveSyncTarget(
  requestedPath: string,
  { home = os.homedir() }: { home?: string } = {},
): Promise<SyncTarget> {
  if (!path.isAbsolute(requestedPath)) {
    throw new InvalidInputError(`Path "${requestedPath}" must be absolute`);
  }
  const resolvedPath = await realpathOfDirectory(requestedPath);

  const [worktreesRoot, ...otherRoots] = await Promise.all(allowedRoots(home).map(realpathIfExists));
  const existingRoots = [worktreesRoot, ...otherRoots].filter((root) => root !== undefined);
  const matchingRoot = existingRoots.find((root) => isInsideOrEqual(root, resolvedPath));
  if (matchingRoot === undefined) {
    throw new PathNotAllowedError(
      `${resolvedPath} is not inside an allowed folder (${allowedRoots(home).join(", ")})`,
    );
  }

  const sourceRoot = await findSourceRoot(resolvedPath, matchingRoot);
  const isAllowedRoot = existingRoots.includes(sourceRoot);
  const isWorkspaceHolder = worktreesRoot !== undefined && path.dirname(sourceRoot) === worktreesRoot;
  if (isAllowedRoot || isWorkspaceHolder) {
    throw new PathNotAllowedError(
      `${sourceRoot} holds many projects; pass a project folder inside it instead`,
    );
  }

  return {
    sourceRoot,
    subdir: sourceRoot === resolvedPath ? undefined : path.relative(sourceRoot, resolvedPath),
    branch: await readGitBranch(sourceRoot),
  };
}

async function realpathOfDirectory(directory: string): Promise<string> {
  let resolved: string;
  try {
    resolved = await fs.realpath(directory);
  } catch {
    throw new PathNotAllowedError(`${directory} does not exist`);
  }
  if (!(await fs.stat(resolved)).isDirectory()) {
    throw new PathNotAllowedError(`${resolved} is not a directory`);
  }
  return resolved;
}

async function realpathIfExists(directory: string): Promise<string | undefined> {
  try {
    return await fs.realpath(directory);
  } catch {
    return undefined;
  }
}

/** The nearest folder from `start` up to `ceiling` that has a `.git` entry, else `start`. */
async function findSourceRoot(start: string, ceiling: string): Promise<string> {
  for (let directory = start; isInsideOrEqual(ceiling, directory); directory = path.dirname(directory)) {
    if (await hasGitEntry(directory)) {
      return directory;
    }
    if (directory === ceiling) {
      break;
    }
  }
  return start;
}

async function hasGitEntry(directory: string): Promise<boolean> {
  try {
    await fs.lstat(path.join(directory, ".git"));
    return true;
  } catch {
    return false;
  }
}

async function readGitBranch(sourceRoot: string): Promise<string | undefined> {
  try {
    const { stdout } = await execFileAsync("git", ["-C", sourceRoot, "rev-parse", "--abbrev-ref", "HEAD"]);
    const branch = stdout.trim();
    return branch === "" || branch === "HEAD" ? undefined : branch;
  } catch {
    return undefined;
  }
}
