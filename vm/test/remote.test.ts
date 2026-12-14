import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { access, chmod, mkdtemp, readFile, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { test } from "node:test";
import { promisify } from "node:util";
import {
  InternalError,
  InvalidInputError,
  MacBusyError,
  MacUnreachableError,
  RefusedError,
} from "../src/core/errors.ts";
import {
  buildRemoteCommand,
  describeSshFailure,
  macHost,
  remoteShellFromEnvironment,
  runMacRun,
  runProcess,
} from "../src/core/remote.ts";

const execFileAsync = promisify(execFile);
const devDispatchScript = path.resolve(import.meta.dirname, "../../scripts/dispatch-over-ssh.sh");
const validDevDispatchPath = "mac-node-dev/lead/.build/release/mac-node-dispatch";

async function createTempDirectory(): Promise<string> {
  return mkdtemp(path.join(process.env.TMPDIR ?? tmpdir(), "remote-test-"));
}

async function writeExecutable(directory: string, name: string, body: string): Promise<string> {
  const file = path.join(directory, name);
  await writeFile(file, `#!/bin/sh\n${body}\n`);
  await chmod(file, 0o755);
  return file;
}

async function createFakeSsh(body: string): Promise<string[]> {
  return [await writeExecutable(await createTempDirectory(), "ssh", body)];
}

test("quotingRoundTripsAwkwardWordsExactly", async () => {
  const words = ["it's", 'say "hi"', "a b", "$HOME", "`id`", "a;b", "back\\slash", "-leading", "two\nlines", "", "'", "''"];

  const { stdout } = await execFileAsync("sh", ["-c", `printf '%s\\0' ${buildRemoteCommand(words)}`]);

  assert.deepEqual(stdout.split("\0").slice(0, -1), words);
});

test("runMacRunSendsHostAndOneQuotedCommandString", async () => {
  const shell = await createFakeSsh(`printf '%s\\n' "$@"`);

  const stdout = await runMacRun(["workspace-init", "--source-path", "/a b/it's"], { timeoutMs: 5000, shell });

  assert.deepEqual(stdout.split("\n"), [macHost, `'mac-run' 'workspace-init' '--source-path' '/a b/it'\\''s'`, ""]);
});

test("runMacRunMapsExitCodesToErrors", async () => {
  const cases = [
    { body: `echo '{"ok":true}'`, expected: null },
    { body: `echo 'ssh: connect to host mac-builder port 22: Connection refused' >&2; exit 255`, expected: new MacUnreachableError("ssh: connect to host mac-builder port 22: Connection refused") },
    { body: `echo 'mac-run: --scheme must not start with -' >&2; exit 65`, expected: new InvalidInputError("--scheme must not start with -") },
    { body: `echo 'mac-node-dispatch: command refused' >&2; exit 126`, expected: new RefusedError("mac-node-dispatch: command refused") },
    { body: `echo 'mac-run: Another action is running in session s' >&2; exit 75`, expected: new MacBusyError("Another action is running in session s") },
    { body: `echo 'mac-run: refused: lands on Finder' >&2; exit 77`, expected: new RefusedError("refused: lands on Finder") },
    { body: `echo 'mac-run: missing --action' >&2; exit 64`, expected: new InternalError("mac-run failed with exit code 64: missing --action") },
    { body: `echo 'mac-run: disk error' >&2; exit 70`, expected: new InternalError("mac-run failed with exit code 70: disk error") },
    { body: `exit 3`, expected: new InternalError("mac-run failed with exit code 3: no message") },
  ];

  for (const { body, expected } of cases) {
    const shell = await createFakeSsh(body);
    const outcome = runMacRun(["status"], { timeoutMs: 5000, shell });
    if (expected === null) {
      assert.equal(await outcome, '{"ok":true}\n');
    } else {
      await assert.rejects(outcome, (error: Error) => {
        assert.equal(error.constructor, expected.constructor);
        assert.equal(error.message, expected.message);
        return true;
      });
    }
  }
});

test("runMacRunReportsATimeoutAsUnreachable", async () => {
  const shell = await createFakeSsh("exec sleep 30");
  const startedAt = Date.now();

  await assert.rejects(runMacRun(["status"], { timeoutMs: 300, shell }), (error: Error) => {
    assert.ok(error instanceof MacUnreachableError);
    assert.equal(error.reason, "no answer within 0 s");
    return true;
  });

  assert.ok(Date.now() - startedAt < 3000);
});

test("runProcessKillsOnlyTheTimedOutChild", async () => {
  let pid = 0;

  const result = await runProcess(["sleep", "30"], { timeoutMs: 200, onSpawn: (spawnedPid) => (pid = spawnedPid) });

  assert.equal(result.timedOut, true);
  await waitUntil(() => !isProcessAlive(pid));
});

test("runProcessDoesNotWaitForAGrandchildHoldingStderrOpen", async () => {
  const startedAt = Date.now();

  const result = await runProcess(["sh", "-c", "sleep 30 >/dev/null & echo out; echo err >&2"], { timeoutMs: 10_000 });

  assert.equal(result.stdout, "out\n");
  assert.equal(result.stderr, "err\n");
  assert.equal(result.exitCode, 0);
  assert.ok(Date.now() - startedAt < 3000);
});

test("describeSshFailureKeepsOnlyTheSafeLastLine", () => {
  assert.equal(
    describeSshFailure("Warning: Identity file /home/x/.ssh/k not accessible\n"),
    "Warning: Identity file <path> not accessible",
  );
  assert.equal(describeSshFailure('Load key "/home/x/.ssh/id_ed25519": bad\n'), "Load key <path> bad");
  assert.equal(describeSshFailure("Could not open ~/.ssh/config\n"), "Could not open <path>");
  assert.equal(
    describeSshFailure("/home/x/.ssh/config line 4: Bad configuration option: secret\n"),
    "ssh configuration error",
  );
  assert.equal(describeSshFailure("first\nPermission denied (publickey).\n\n"), "Permission denied (publickey).");
  assert.equal(describeSshFailure(""), "ssh failed without a message");
});

test("remoteShellIsPlainSshWithoutDevDispatch", () => {
  assert.deepEqual(remoteShellFromEnvironment({}), ["ssh", "-T", "-o", "BatchMode=yes"]);
});

test("remoteShellIsTheDispatchScriptInDevMode", async () => {
  const shell = remoteShellFromEnvironment({ MAC_NODE_DEV_DISPATCH: validDevDispatchPath });

  assert.deepEqual(shell, [devDispatchScript]);
  await access(shell[0] ?? "");
});

test("remoteShellRejectsHostileDevDispatchValues", () => {
  for (const hostile of ["../x", "/abs", "a;rm -rf x", "$(id)", "a b", "~/x", "", "a/../b"]) {
    assert.throws(
      () => remoteShellFromEnvironment({ MAC_NODE_DEV_DISPATCH: hostile }),
      (error: Error) => error instanceof InternalError && error.message.startsWith("MAC_NODE_DEV_DISPATCH ") && (hostile === "" || !error.message.includes(hostile)),
      hostile,
    );
  }
});

test("dispatchScriptRefusesHostileValuesWithoutCallingSsh", async () => {
  for (const hostile of ["../x", "/abs", "a;rm -rf x", "$(id)", "a b", "~/x", ""]) {
    const directory = await createTempDirectory();
    await writeExecutable(directory, "ssh", `echo called > "${directory}/called"`);

    const exitCode = await runDispatchScript(directory, hostile, ["mac-builder", "'mac-run' 'status'"]);

    assert.equal(exitCode, 2, hostile);
    await assert.rejects(access(path.join(directory, "called")), `ssh was called for ${hostile}`);
  }
});

test("dispatchScriptPutsQuotedCommandAndDispatchPathInOneRemoteString", async () => {
  const directory = await createTempDirectory();
  await writeExecutable(directory, "ssh", `printf '%s\\n' "$@" > "${directory}/args"`);

  const exitCode = await runDispatchScript(directory, validDevDispatchPath, ["mac-builder", `'mac-run' 'a'\\''b'`]);

  assert.equal(exitCode, 0);
  const args = (await readFile(path.join(directory, "args"), "utf8")).split("\n");
  assert.deepEqual(args.slice(0, 5), ["-T", "-o", "BatchMode=yes", "mac-builder", "--"]);
  const remoteCommand = `exec env SSH_ORIGINAL_COMMAND='${"'mac-run' 'a'\\''b'".replaceAll("'", "'\\''")}' '${validDevDispatchPath}'`;
  assert.equal(args[5], remoteCommand);
});

async function runDispatchScript(fakeSshDirectory: string, devDispatchPath: string, args: string[]): Promise<number> {
  try {
    await execFileAsync(devDispatchScript, args, {
      env: { PATH: `${fakeSshDirectory}:${process.env.PATH}`, MAC_NODE_DEV_DISPATCH: devDispatchPath },
    });
    return 0;
  } catch (error) {
    return (error as { code: number }).code;
  }
}

function isProcessAlive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

async function waitUntil(condition: () => boolean): Promise<void> {
  for (let attempt = 0; attempt < 50 && !condition(); attempt++) {
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
  assert.ok(condition());
}
