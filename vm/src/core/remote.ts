import { spawn } from "node:child_process";
import path from "node:path";
import { InternalError, InvalidInputError, MacBusyError, MacUnreachableError, RefusedError } from "./errors.ts";

export const macHost = "mac-builder";

export const devDispatchVariable = "MAC_NODE_DEV_DISPATCH";
const devDispatchScript = path.resolve(import.meta.dirname, "../../../scripts/dispatch-over-ssh.sh");
const sshShell = ["ssh", "-T", "-o", "BatchMode=yes"];
const sshConnectionFailedExitCode = 255;
const dispatchRefusedExitCode = 126;
const macRunInvalidInputExitCode = 65;
const macRunBusyExitCode = 75;
const macRunRefusedExitCode = 77;
const macRunErrorPrefix = "mac-run: ";

/** How long stderr may keep arriving after the child exited and closed stdout. */
const stderrGraceMs = 200;

export function quoteForShell(word: string): string {
  return `'${word.replaceAll("'", "'\\''")}'`;
}

/** One ssh argument: the words quoted and joined by spaces, as the Mac splits them again. */
export function buildRemoteCommand(words: readonly string[]): string {
  return words.map(quoteForShell).join(" ");
}

/**
 * The argv prefix placed before the host, for mac-run calls and for rsync's `-e`.
 * With MAC_NODE_DEV_DISPATCH set (development only) it is the script that runs the dispatch binary over ssh.
 */
export function remoteShellFromEnvironment(env: NodeJS.ProcessEnv): string[] {
  const devDispatchPath = env[devDispatchVariable];
  if (devDispatchPath === undefined) {
    return sshShell;
  }
  requireValidDevDispatchPath(devDispatchPath);
  return [devDispatchScript];
}

function requireValidDevDispatchPath(devDispatchPath: string): void {
  const problem = findDevDispatchPathProblem(devDispatchPath);
  if (problem !== undefined) {
    throw new InternalError(`${devDispatchVariable} ${problem}`);
  }
}

function findDevDispatchPathProblem(devDispatchPath: string): string | undefined {
  if (devDispatchPath === "") {
    return "is empty";
  }
  if (devDispatchPath.startsWith("/") || devDispatchPath.startsWith("~")) {
    return "must be relative to builder's home (no leading / or ~)";
  }
  if (!/^[A-Za-z0-9._/-]+$/.test(devDispatchPath)) {
    return "may only contain letters, digits, '.', '_', '/' and '-'";
  }
  if (devDispatchPath.split("/").includes("..")) {
    return "must not contain a '..' component";
  }
  return undefined;
}

export interface RunProcessOptions {
  timeoutMs: number;
  onSpawn?: (pid: number) => void;
}

export interface ProcessResult {
  exitCode: number | null;
  signal: NodeJS.Signals | null;
  stdout: string;
  stderr: string;
  timedOut: boolean;
}

/**
 * Runs argv without a shell. Finishes when the child has exited and closed stdout, not when stderr closes:
 * an ssh ControlMaster started by the call can keep stderr open for minutes.
 */
export function runProcess(argv: readonly string[], options: RunProcessOptions): Promise<ProcessResult> {
  return new Promise((resolve, reject) => {
    const [command, ...args] = argv;
    if (command === undefined) {
      reject(new InternalError("cannot run an empty command"));
      return;
    }
    const child = spawn(command, args, { stdio: ["ignore", "pipe", "pipe"] });
    if (child.pid !== undefined) {
      options.onSpawn?.(child.pid);
    }

    let stdout = "";
    let stderr = "";
    let exit: { exitCode: number | null; signal: NodeJS.Signals | null } | undefined;
    let isStdoutEnded = false;
    let isStderrEnded = false;
    let isSettled = false;

    const settle = (result: ProcessResult) => {
      if (isSettled) {
        return;
      }
      isSettled = true;
      clearTimeout(timeout);
      child.stdout.destroy(); // a leftover grandchild must not keep our process alive through its pipes
      child.stderr.destroy();
      resolve(result);
    };
    const settleAfterExit = () => {
      if (exit === undefined || !isStdoutEnded) {
        return;
      }
      const { exitCode, signal } = exit;
      const result = { exitCode, signal, stdout, stderr, timedOut: false };
      if (isStderrEnded) {
        settle(result);
      } else {
        setTimeout(() => settle({ ...result, stderr }), stderrGraceMs);
      }
    };

    const timeout = setTimeout(() => {
      child.kill("SIGKILL");
      settle({ exitCode: null, signal: "SIGKILL", stdout, stderr, timedOut: true });
    }, options.timeoutMs);

    child.stdout.setEncoding("utf8");
    child.stderr.setEncoding("utf8");
    child.stdout.on("data", (chunk: string) => (stdout += chunk));
    child.stderr.on("data", (chunk: string) => (stderr += chunk));
    child.stdout.on("end", () => {
      isStdoutEnded = true;
      settleAfterExit();
    });
    child.stderr.on("end", () => {
      isStderrEnded = true;
      settleAfterExit();
    });
    child.on("exit", (exitCode, signal) => {
      exit = { exitCode, signal };
      settleAfterExit();
    });
    child.on("error", (error) => {
      clearTimeout(timeout);
      reject(new InternalError(`cannot start ${command}: ${error.message}`));
    });

  });
}

/** The last stderr line of a failed ssh with paths and key or config details removed, so it is safe to show. */
export function describeSshFailure(stderr: string): string {
  const lastLine = lastNonEmptyLine(stderr);
  if (lastLine === undefined) {
    return "ssh failed without a message";
  }
  if (/config/i.test(lastLine) && /\bline \d+/i.test(lastLine)) {
    return "ssh configuration error";
  }
  return lastLine
    .split(/\s+/)
    .map((token) => (token.includes("/") || token.startsWith("~") ? "<path>" : token))
    .join(" ");
}

function lastNonEmptyLine(text: string): string | undefined {
  return text
    .split("\n")
    .map((line) => line.trim())
    .findLast((line) => line !== "");
}

export interface RunMacRunOptions {
  timeoutMs: number;
  shell?: readonly string[];
}

/** Runs `mac-run <words>` on the Mac and returns its stdout; failures become the core's typed errors. */
export async function runMacRun(words: readonly string[], options: RunMacRunOptions): Promise<string> {
  const shell = options.shell ?? sshShell;
  const result = await runProcess([...shell, macHost, buildRemoteCommand(["mac-run", ...words])], {
    timeoutMs: options.timeoutMs,
  });
  if (result.timedOut) {
    throw new MacUnreachableError(`no answer within ${Math.round(options.timeoutMs / 1000)} s`);
  }
  if (result.exitCode === 0) {
    return result.stdout;
  }
  throw toMacRunError(result);
}

function toMacRunError(result: ProcessResult): Error {
  if (result.exitCode === sshConnectionFailedExitCode) {
    return new MacUnreachableError(describeSshFailure(result.stderr));
  }
  if (result.exitCode === null) {
    // ssh itself was killed, so the session is gone; mac-run on the Mac is unaffected.
    return new MacUnreachableError(`ssh was killed by ${result.signal}`);
  }
  const message = describeMacRunFailure(result.stderr);
  if (result.exitCode === macRunInvalidInputExitCode) {
    return new InvalidInputError(message);
  }
  if (result.exitCode === macRunBusyExitCode) {
    return new MacBusyError(message);
  }
  if (result.exitCode === dispatchRefusedExitCode || result.exitCode === macRunRefusedExitCode) {
    return new RefusedError(message);
  }
  return new InternalError(`mac-run failed with exit code ${result.exitCode}: ${message}`);
}

function describeMacRunFailure(stderr: string): string {
  const line = lastNonEmptyLine(stderr) ?? "no message";
  return line.startsWith(macRunErrorPrefix) ? line.slice(macRunErrorPrefix.length) : line;
}
