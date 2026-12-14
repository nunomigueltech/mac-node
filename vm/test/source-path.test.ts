import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import * as fs from "node:fs/promises";
import * as os from "node:os";
import * as path from "node:path";
import { afterEach, beforeEach, describe, it } from "node:test";
import { InvalidInputError, PathNotAllowedError } from "../src/core/errors.ts";
import { allowedRoots, resolveSyncTarget } from "../src/core/source-path.ts";

let home: string;

beforeEach(async () => {
  home = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), "source-path-")));
});

afterEach(async () => {
  await fs.rm(home, { recursive: true, force: true });
});

async function makeDirectory(...segments: string[]): Promise<string> {
  const directory = path.join(home, ...segments);
  await fs.mkdir(directory, { recursive: true });
  return directory;
}

async function makeRepository(...segments: string[]): Promise<string> {
  const directory = await makeDirectory(...segments);
  await fs.mkdir(path.join(directory, ".git"));
  return directory;
}

describe("allowedRoots", () => {
  it("listsWorktreesDevAndProjectsUnderHome", () => {
    assert.deepEqual(allowedRoots("/h"), ["/h/.paseo/worktrees", "/h/dev", "/h/projects"]);
  });
});

describe("resolveSyncTarget", () => {
  it("usesTheRepositoryAsSourceRootForASubfolder", async () => {
    const repo = await makeRepository("dev", "app");
    const subfolder = await makeDirectory("dev", "app", "ios", "App");
    const target = await resolveSyncTarget(subfolder, { home });
    assert.equal(target.sourceRoot, repo);
    assert.equal(target.subdir, path.join("ios", "App"));
  });

  it("leavesSubdirUndefinedAtTheRepositoryRoot", async () => {
    const repo = await makeRepository("projects", "app");
    const target = await resolveSyncTarget(repo, { home });
    assert.deepEqual([target.sourceRoot, target.subdir], [repo, undefined]);
  });

  it("acceptsAGitFileAsRepositoryMarker", async () => {
    const worktree = await makeDirectory("dev", "linked");
    await fs.writeFile(path.join(worktree, ".git"), "gitdir: elsewhere\n");
    const target = await resolveSyncTarget(await makeDirectory("dev", "linked", "src"), { home });
    assert.equal(target.sourceRoot, worktree);
  });

  it("usesThePathItselfWithoutGitRepository", async () => {
    const folder = await makeDirectory("dev", "plain", "sub");
    const target = await resolveSyncTarget(folder, { home });
    assert.deepEqual([target.sourceRoot, target.subdir], [folder, undefined]);
  });

  it("acceptsProjectsInsideAPaseoWorkspace", async () => {
    const repo = await makeRepository(".paseo", "worktrees", "abc", "repo");
    const target = await resolveSyncTarget(path.join(repo), { home });
    assert.equal(target.sourceRoot, repo);
  });

  it("refusesPathsOutsideTheAllowedRoots", async () => {
    await makeDirectory("dev");
    await assert.rejects(resolveSyncTarget("/etc", { home }), PathNotAllowedError);
  });

  it("refusesASiblingFolderSharingTheRootNamePrefix", async () => {
    await makeDirectory("dev");
    const sibling = await makeDirectory("dev2", "x");
    await assert.rejects(resolveSyncTarget(sibling, { home }), PathNotAllowedError);
  });

  it("namesTheResolvedPathAndAllowedRootsWhenRefusing", async () => {
    await assert.rejects(resolveSyncTarget("/etc", { home }), (error: Error) => {
      assert.match(error.message, /\/etc/);
      assert.match(error.message, new RegExp(path.join(home, "dev")));
      return true;
    });
  });

  it("refusesASymlinkInsideAllowedRootPointingOutside", async () => {
    await makeDirectory("dev");
    const outside = await makeDirectory("elsewhere");
    await fs.symlink(outside, path.join(home, "dev", "escape"));
    await assert.rejects(resolveSyncTarget(path.join(home, "dev", "escape"), { home }), PathNotAllowedError);
  });

  it("acceptsASymlinkOutsidePointingInsideWithTheResolvedSourceRoot", async () => {
    const repo = await makeRepository("dev", "app");
    const link = path.join(home, "shortcut");
    await fs.symlink(repo, link);
    const target = await resolveSyncTarget(link, { home });
    assert.equal(target.sourceRoot, repo);
  });

  it("normalisesDotDotSegments", async () => {
    const repo = await makeRepository("dev", "app");
    await makeDirectory("dev", "other");
    const target = await resolveSyncTarget(`${home}/dev/other/../app`, { home });
    assert.equal(target.sourceRoot, repo);
  });

  it("refusesAnAllowedRootItself", async () => {
    const dev = await makeDirectory("dev");
    await assert.rejects(resolveSyncTarget(dev, { home }), /project folder/);
  });

  it("refusesARepositoryThatIsAnAllowedRoot", async () => {
    const dev = await makeRepository("dev");
    await assert.rejects(resolveSyncTarget(path.join(dev, "app"), { home }), PathNotAllowedError);
  });

  it("refusesAWorkspaceFolderWithoutGit", async () => {
    const workspace = await makeDirectory(".paseo", "worktrees", "abc");
    await assert.rejects(resolveSyncTarget(workspace, { home }), /project folder/);
  });

  it("refusesANonexistentPath", async () => {
    await assert.rejects(resolveSyncTarget(path.join(home, "dev", "missing"), { home }), /does not exist/);
  });

  it("refusesAFile", async () => {
    await makeDirectory("dev");
    const file = path.join(home, "dev", "file.txt");
    await fs.writeFile(file, "x");
    await assert.rejects(resolveSyncTarget(file, { home }), /not a directory/);
  });

  it("rejectsARelativePath", async () => {
    await assert.rejects(resolveSyncTarget("dev/app", { home }), InvalidInputError);
  });

  it("readsTheBranchFromARealRepository", async () => {
    const repo = await makeDirectory("dev", "app");
    execFileSync("git", ["init", "-q", "-b", "feature-x", repo]);
    execFileSync("git", ["-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "init"]);
    const target = await resolveSyncTarget(repo, { home });
    assert.equal(target.branch, "feature-x");
  });

  it("leavesBranchUndefinedWhenGitFails", async () => {
    const folder = await makeDirectory("dev", "plain");
    const target = await resolveSyncTarget(folder, { home });
    assert.equal(target.branch, undefined);
  });
});
