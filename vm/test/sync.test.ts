import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { InternalError, InvalidInputError } from "../src/core/errors.ts";
import {
  buildDownloadArgv,
  buildUploadArgv,
  classifyRsyncExit,
  localResultsDirectory,
  resolveInsideDirectory,
  resultsRootFromEnvironment,
  syncSkipPatterns,
} from "../src/core/sync.ts";

const remoteShell = ["ssh", "-T", "-o", "BatchMode=yes"];
const workspaceId = "0123456789abcdef";
const jobId = "20260101-120000-abcdef";

describe("syncSkipPatterns", () => {
  it("listsTheSecretAndBuildOutputPatternsInOrder", () => {
    assert.deepEqual(syncSkipPatterns, [
      ".git", ".claude/worktrees", ".env*", "*.pem", "*.p12", "*.key", "id_*",
      "DerivedData", ".build", "build/", "node_modules",
    ]);
  });
});

describe("buildUploadArgv", () => {
  it("buildsTheExactRsyncCommand", () => {
    const argv = buildUploadArgv({ remoteShell, sourceRoot: "/home/u/dev/app", srcPath: `${workspaceId}/src/` });
    assert.deepEqual(argv, [
      "rsync", "-a", "--delete", "--timeout=60", "-e", "ssh -T -o BatchMode=yes",
      ...syncSkipPatterns.map((pattern) => `--exclude=${pattern}`),
      "/home/u/dev/app/", `mac-builder:${workspaceId}/src/`,
    ]);
  });

  it("neverDereferencesSymlinksOrDeletesExcludedFiles", () => {
    const argv = buildUploadArgv({ remoteShell, sourceRoot: "/r", srcPath: `${workspaceId}/src/` });
    assert.equal(argv.includes("-L"), false);
    assert.equal(argv.includes("--delete-excluded"), false);
  });

  for (const srcPath of ["", `${workspaceId}/src`, `${workspaceId}/`, "../src/", `${workspaceId}/src/x`, "ABCDEF0123456789/src/", "abc/src/"]) {
    it(`rejectsSrcPath"${srcPath}"`, () => {
      assert.throws(() => buildUploadArgv({ remoteShell, sourceRoot: "/r", srcPath }), InternalError);
    });
  }
});

describe("buildDownloadArgv", () => {
  it("buildsTheExactRsyncCommand", () => {
    const argv = buildDownloadArgv({ remoteShell, workspaceId, jobId, destination: "/out/dir" });
    assert.deepEqual(argv, [
      "rsync", "-a", "--timeout=60", "-e", "ssh -T -o BatchMode=yes", "--exclude=*.xcresult",
      `mac-builder:${workspaceId}/results/${jobId}/`, "/out/dir/",
    ]);
  });

  it("rejectsInvalidIds", () => {
    assert.throws(() => buildDownloadArgv({ remoteShell, workspaceId: "../x", jobId, destination: "/o" }), InvalidInputError);
    assert.throws(() => buildDownloadArgv({ remoteShell, workspaceId, jobId: "../x", destination: "/o" }), InvalidInputError);
  });
});

describe("classifyRsyncExit", () => {
  const table: Array<[number | null, boolean, string]> = [
    [0, false, "success"],
    [24, false, "success"],
    [10, false, "unreachable"],
    [12, false, "unreachable"],
    [30, false, "unreachable"],
    [35, false, "unreachable"],
    [255, false, "unreachable"],
    [null, false, "unreachable"],
    [0, true, "unreachable"],
    [1, false, "failed"],
    [23, false, "failed"],
    [11, false, "failed"],
  ];
  for (const [exitCode, timedOut, expected] of table) {
    it(`classifiesExit${exitCode}TimedOut${timedOut}As${expected}`, () => {
      assert.equal(classifyRsyncExit(exitCode, timedOut), expected);
    });
  }
});

describe("resultsRootFromEnvironment", () => {
  it("usesTheEnvironmentVariableWhenSet", () => {
    assert.equal(resultsRootFromEnvironment({ MAC_TEST_RESULTS_DIR: "/data/results" }, "/h"), "/data/results");
  });

  it("defaultsToScreenshotsUnderHome", () => {
    assert.equal(resultsRootFromEnvironment({}, "/h"), "/h/screenshots/mac-test");
  });

  it("rejectsARelativeEnvironmentValue", () => {
    assert.throws(() => resultsRootFromEnvironment({ MAC_TEST_RESULTS_DIR: "results" }, "/h"), InvalidInputError);
  });
});

describe("localResultsDirectory", () => {
  it("joinsRootWorkspaceAndJob", () => {
    assert.equal(localResultsDirectory("/r", workspaceId, jobId), `/r/${workspaceId}/${jobId}`);
  });

  it("rejectsInvalidIds", () => {
    assert.throws(() => localResultsDirectory("/r", "..", jobId), InvalidInputError);
    assert.throws(() => localResultsDirectory("/r", workspaceId, ".."), InvalidInputError);
  });
});

describe("resolveInsideDirectory", () => {
  for (const escaping of ["../x", "/etc/passwd", "a/../../x", ".."]) {
    it(`rejects"${escaping}"`, () => {
      assert.equal(resolveInsideDirectory("/out/job", escaping), undefined);
    });
  }

  it("acceptsANestedRelativePath", () => {
    assert.equal(resolveInsideDirectory("/out/job", "attachments/shot.png"), "/out/job/attachments/shot.png");
  });

  it("rejectsASiblingSharingTheDirectoryNamePrefix", () => {
    assert.equal(resolveInsideDirectory("/out/job", "../job2/x"), undefined);
  });
});
