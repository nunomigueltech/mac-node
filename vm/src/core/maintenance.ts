import * as fs from "node:fs/promises";
import * as path from "node:path";
import { MacUnreachableError } from "./errors.ts";
import { retryWhileMacUnreachable, type CallOptions, type MacNode } from "./jobs.ts";
import type { DoctorCheck, DrainResult, GcResult, GcSchedule, WorkspaceSummary } from "./mac-run.ts";
import { macHost } from "./remote.ts";
import { allowedRoots, isInsideOrEqual } from "./source-path.ts";

// Cleanup (gc), draining and the VM side of doctor.

const drainPollIntervalMs = 30_000;
const probeTimeoutMs = 10_000;
const forcedCommandTimeoutMs = 20_000;
const macReachableTimeoutMs = 15_000;

const macAddress = "192.168.1.210";
const macUser = "builder";
const egressChain = "PASEO-EGRESS";
const egressScriptPath = "/usr/local/sbin/paseo-egress.sh";
const dispatchRefusedExitCode = 126;
const installedWrapperPaths = ["/usr/local/bin/mac-node-mcp", "/usr/local/bin/mac-test"];
const installedLibraryPath = "/usr/local/lib/mac-node";
const mcpCommandPath = "/usr/local/bin/mac-node-mcp";
const mcpServerName = "mac-node";
const managedMcpPath = "/etc/claude-code/managed-mcp.json";
const timerUnits = ["mac-node-reap.timer", "mac-node-gc-nightly.timer", "mac-node-gc-weekly.timer"];
const devDispatchVariable = "MAC_NODE_DEV_DISPATCH";

// ---------------------------------------------------------------------------------------------
// gc

export type PathState = "present" | "absent" | "unknown";
export type ProbePath = (absolutePath: string) => Promise<PathState>;

export interface GoneWorkspaceDecision {
  goneWorkspaceIds: string[];
  warnings: string[];
}

/** `absent` only for ENOENT: any other error (permissions, an unmounted volume) leaves the path's state unknown. */
export const probePathOnDisk: ProbePath = async (absolutePath) => {
  try {
    await fs.stat(absolutePath);
    return "present";
  } catch (error) {
    return (error as NodeJS.ErrnoException).code === "ENOENT" ? "absent" : "unknown";
  }
};

/**
 * Agent workspaces whose source folder was deleted. A workspace counts only when its source lies under an
 * allowed root that itself exists, so an unmounted folder never makes everything look gone. If all of
 * several agent workspaces look gone, none is declared gone.
 */
export async function decideGoneWorkspaces(
  workspaces: readonly WorkspaceSummary[],
  roots: readonly string[],
  probePath: ProbePath,
): Promise<GoneWorkspaceDecision> {
  const agentWorkspacesUnderRoots = workspaces.flatMap((workspace) => {
    const root = roots.find((candidate) => path.isAbsolute(workspace.source_path) && isInsideOrEqual(candidate, workspace.source_path));
    return workspace.client !== "ci" && root !== undefined ? [{ workspace, root }] : [];
  });

  const rootStates = new Map(await Promise.all(roots.map(async (root) => [root, await probePath(root)] as const)));
  const goneWorkspaceIds: string[] = [];
  for (const { workspace, root } of agentWorkspacesUnderRoots) {
    if (rootStates.get(root) === "present" && (await probePath(workspace.source_path)) === "absent") {
      goneWorkspaceIds.push(workspace.workspace_id);
    }
  }

  const agentWorkspaceCount = agentWorkspacesUnderRoots.length;
  if (agentWorkspaceCount > 1 && goneWorkspaceIds.length === agentWorkspaceCount) {
    return {
      goneWorkspaceIds: [],
      warnings: [
        `all ${agentWorkspaceCount} agent workspaces look gone; skipping the gone rule this run — check that ~/.paseo/worktrees, ~/dev and ~/projects are mounted`,
      ],
    };
  }
  return { goneWorkspaceIds, warnings: [] };
}

export interface CleanupRequest {
  isDryRun: boolean;
  schedule?: Exclude<GcSchedule, "regular">;
}

export interface CleanupReport {
  gc: GcResult;
  goneWorkspaceIds: string[];
  warnings: string[];
}

/**
 * Finds the gone workspaces, then runs gc on the Mac. A dry run only reads, so it is retried while the Mac
 * is unreachable; a real run is not, because a run that timed out may still be going and a second one
 * would meet its lock.
 */
export async function runCleanup(
  node: MacNode,
  request: CleanupRequest,
  options: CallOptions,
  probePath: ProbePath = probePathOnDisk,
): Promise<CleanupReport> {
  const { workspaces } = await retryWhileMacUnreachable(node, options, () => node.macRun.workspaces());
  const { goneWorkspaceIds, warnings } = await decideGoneWorkspaces(workspaces, allowedRoots(node.home), probePath);
  const gcRequest = { ...request, goneWorkspaceIds };

  if (request.isDryRun) {
    const gc = await retryWhileMacUnreachable(node, options, () => node.macRun.gc(gcRequest));
    return { gc, goneWorkspaceIds, warnings };
  }
  try {
    return { gc: await node.macRun.gc(gcRequest), goneWorkspaceIds, warnings };
  } catch (error) {
    if (error instanceof MacUnreachableError) {
      throw new MacUnreachableError(
        error.reason,
        `Mac unreachable during cleanup (${error.reason}); the cleanup may still be running on the Mac. Run a dry run to see the state.`,
      );
    }
    throw error;
  }
}

// ---------------------------------------------------------------------------------------------
// drain

export interface DrainWatch {
  /** Called with every answer, the first one included. */
  onStatus: (status: DrainResult) => void;
  interrupted?: AbortSignal;
}

export interface DrainOutcome {
  finalStatus: DrainResult;
  /** True when the caller stopped waiting before the Mac was safe to restart. */
  wasInterrupted: boolean;
}

/** Idempotent, so retried while the Mac is unreachable. */
export function setDraining(node: MacNode, isResume: boolean, options: CallOptions): Promise<DrainResult> {
  return retryWhileMacUnreachable(node, options, () => node.macRun.drain({ isResume }));
}

/** Starts draining, then asks every 30 s until running jobs and sessions are gone. Draining stays on if interrupted. */
export async function drainUntilSafe(node: MacNode, watch: DrainWatch, options: () => CallOptions): Promise<DrainOutcome> {
  let status = await setDraining(node, false, options());
  while (true) {
    watch.onStatus(status);
    if (status.safe_to_restart) {
      return { finalStatus: status, wasInterrupted: false };
    }
    if (await isInterruptedDuring(node.sleep(drainPollIntervalMs), watch.interrupted)) {
      return { finalStatus: status, wasInterrupted: true };
    }
    status = await setDraining(node, false, options());
  }
}

async function isInterruptedDuring(work: Promise<void>, signal?: AbortSignal): Promise<boolean> {
  if (signal === undefined) {
    await work;
    return false;
  }
  if (signal.aborted) {
    return true;
  }
  const interruption = new Promise<true>((resolve) => signal.addEventListener("abort", () => resolve(true), { once: true }));
  return Promise.race([work.then(() => false), interruption]);
}

// ---------------------------------------------------------------------------------------------
// doctor (VM side)

export interface EntryInfo {
  uid: number;
  mode: number;
  isDirectory: boolean;
}

/** What the VM checks read from the machine; tests replace it. */
export interface HostProbes {
  env: NodeJS.ProcessEnv;
  /** Undefined when the file does not exist. */
  readTextFile: (filePath: string) => Promise<string | undefined>;
  /** Undefined when the entry does not exist. A symlink is described itself unless `followLinks`. */
  statEntry: (entryPath: string, options: { followLinks: boolean }) => Promise<EntryInfo | undefined>;
}

export function createHostProbes(env: NodeJS.ProcessEnv = process.env): HostProbes {
  return {
    env,
    readTextFile: (filePath) => ignoreMissing(fs.readFile(filePath, "utf8")),
    statEntry: async (entryPath, { followLinks }) => {
      const stats = await ignoreMissing(followLinks ? fs.stat(entryPath) : fs.lstat(entryPath));
      return stats && { uid: stats.uid, mode: stats.mode, isDirectory: stats.isDirectory() };
    },
  };
}

async function ignoreMissing<Value>(pending: Promise<Value>): Promise<Value | undefined> {
  try {
    return await pending;
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") {
      return undefined;
    }
    throw error;
  }
}

type CheckOutcome = Omit<DoctorCheck, "name">;

const pass = (detail: string): CheckOutcome => ({ status: "pass", detail, fix: "" });
const outcomeFor = (problems: string[], passDetail: string, fix: string): CheckOutcome =>
  problems.length === 0 ? pass(passDetail) : { status: "fail", detail: problems.join("; "), fix };

/** Lines of `ssh -G`: lower-case option name, a space, then the value. The first line of an option wins. */
export function parseSshConfigDump(dump: string): Map<string, string> {
  const options = new Map<string, string>();
  for (const line of dump.split("\n")) {
    const separatorIndex = line.indexOf(" ");
    const name = line.slice(0, separatorIndex);
    if (separatorIndex > 0 && !options.has(name)) {
      options.set(name, line.slice(separatorIndex + 1).trim());
    }
  }
  return options;
}

export function findSshAliasProblems(dump: string): string[] {
  const options = parseSshConfigDump(dump);
  const expectations = [
    ["hostname", macAddress],
    ["user", macUser],
    ["stricthostkeychecking", "true"],
  ] as const;
  return expectations.flatMap(([option, expected]) => {
    const actual = options.get(option);
    return actual === expected ? [] : [`${option} is ${actual ?? "not set"}, expected ${expected}`];
  });
}

/**
 * The script must allow the Mac's ssh port inside the egress chain before the chain's first REJECT, and
 * must not add a rule for the Mac to OUTPUT, where it was silently bypassed.
 */
export function findEgressRuleProblems(script: string): string[] {
  const lines = script.split("\n").filter((line) => !line.trim().startsWith("#"));
  const isMacException = (line: string) =>
    new RegExp(`iptables\\s+-[AI]\\s+${egressChain}\\b`).test(line) &&
    new RegExp(`-d\\s+${macAddress.replaceAll(".", "\\.")}(/32)?(\\s|$)`).test(line) &&
    /-p\s+tcp\b/.test(line) &&
    /--dport\s+22\b/.test(line) &&
    /-j\s+ACCEPT\b/.test(line);
  const isChainReject = (line: string) => line.includes(egressChain) && /-j\s+REJECT\b/.test(line);

  const problems: string[] = [];
  const exceptionIndex = lines.findIndex(isMacException);
  const firstRejectIndex = lines.findIndex(isChainReject);
  if (exceptionIndex === -1) {
    problems.push(`no ACCEPT rule for ${macAddress} port 22 in ${egressChain}`);
  } else if (firstRejectIndex !== -1 && exceptionIndex >= firstRejectIndex) {
    problems.push(`the ACCEPT rule for ${macAddress} comes after the first REJECT rule of ${egressChain}`);
  }
  if (lines.some((line) => /iptables\s+-[AIR]\s+OUTPUT\b/.test(line) && line.includes(macAddress))) {
    problems.push(`a rule for ${macAddress} is added to OUTPUT`);
  }
  return problems;
}

export function classifyForcedCommandExit({ exitCode, timedOut }: { exitCode: number | null; timedOut: boolean }): CheckOutcome {
  const fix = "On the Mac run: sudo install/mac.sh authorize-key";
  if (exitCode === dispatchRefusedExitCode) {
    return pass("mac-node-dispatch refused an arbitrary command");
  }
  if (exitCode === 0) {
    return { status: "fail", detail: `ssh ${macHost} ran an arbitrary command: the key is not restricted to mac-node-dispatch`, fix };
  }
  const reason = timedOut ? "ssh did not answer in time" : `ssh exited with ${exitCode}`;
  return { status: "warn", detail: `${reason}; could not tell whether the key is restricted`, fix };
}

export function findFilePermissionProblems(name: string, entry: EntryInfo | undefined, options: { isDirectory: boolean }): string[] {
  if (entry === undefined) {
    return [`${name} does not exist`];
  }
  const problems: string[] = [];
  if (entry.isDirectory !== options.isDirectory) {
    problems.push(`${name} is not a ${options.isDirectory ? "directory" : "file"}`);
  }
  if (entry.uid !== 0) {
    problems.push(`${name} is owned by uid ${entry.uid}, not root`);
  }
  if ((entry.mode & 0o022) !== 0) {
    problems.push(`${name} is writable by group or others (mode ${(entry.mode & 0o7777).toString(8)})`);
  }
  return problems;
}

export function findClaudeRegistrationProblem(claudeJson: string | undefined): string | undefined {
  if (claudeJson === undefined) {
    return "~/.claude.json does not exist";
  }
  let command: unknown;
  try {
    command = JSON.parse(claudeJson)?.mcpServers?.[mcpServerName]?.command;
  } catch {
    return "~/.claude.json is not valid JSON";
  }
  return command === mcpCommandPath ? undefined : `~/.claude.json has no mcpServers["${mcpServerName}"] with command ${mcpCommandPath}`;
}

/** Looks for `command = "<path>"` inside the `[mcp_servers.mac-node]` table, line by line. */
export function findCodexRegistrationProblem(toml: string | undefined): string | undefined {
  if (toml === undefined) {
    return "~/.codex/config.toml does not exist";
  }
  const tableHeaders = [`[mcp_servers.${mcpServerName}]`, `[mcp_servers."${mcpServerName}"]`];
  let isInsideTable = false;
  for (const rawLine of toml.split("\n")) {
    const line = rawLine.trim();
    if (line.startsWith("[")) {
      isInsideTable = tableHeaders.includes(line);
    } else if (isInsideTable && /^command\s*=\s*["']/.test(line) && line.replace(/^command\s*=\s*/, "").slice(1, -1) === mcpCommandPath) {
      return undefined;
    }
  }
  return `~/.codex/config.toml has no [mcp_servers.${mcpServerName}] table with command = "${mcpCommandPath}"`;
}

/** Pairs `systemctl is-active` output lines with the units asked about. */
export function findInactiveTimers(isActiveOutput: string): string[] {
  const states = isActiveOutput.split("\n").map((line) => line.trim()).filter((line) => line !== "");
  return timerUnits.flatMap((unit, index) => (states[index] === "active" ? [] : [`${unit} is ${states[index] ?? "unknown"}`]));
}

export interface DoctorReport {
  checks: DoctorCheck[];
  /** True when the Mac did not answer, so its own checks are missing. */
  isMacUnreachable: boolean;
}

interface MacProbe {
  outcome: CheckOutcome;
  isAnswering: boolean;
  isUnreachable: boolean;
}

async function probeMac(node: MacNode): Promise<MacProbe> {
  try {
    await node.macRun.status(macReachableTimeoutMs);
    return { outcome: pass("mac-run status answered"), isAnswering: true, isUnreachable: false };
  } catch (error) {
    const isUnreachable = error instanceof MacUnreachableError;
    const detail = isUnreachable ? `unreachable: ${error.reason}` : error instanceof Error ? error.message : String(error);
    const fix = "Check the Mac's IP address and lease, that Remote Login is on, and the egress rule";
    return { outcome: { status: "fail", detail, fix }, isAnswering: false, isUnreachable };
  }
}

/** The VM's own checks in a fixed order, then the Mac's when it answers. */
export async function runDoctor(node: MacNode, host: HostProbes, options: { isInteractive: boolean }): Promise<DoctorReport> {
  const macProbe = await probeMac(node);
  const home = node.home;
  const runProbe = (argv: string[], timeoutMs = probeTimeoutMs) => node.runProcess(argv, { timeoutMs });

  const checks: [string, () => Promise<CheckOutcome>][] = [
    ["ssh-alias", async () => {
      const result = await runProbe(["ssh", "-G", macHost]);
      const problems = result.exitCode === 0 ? findSshAliasProblems(result.stdout) : [`ssh -G ${macHost} failed`];
      return outcomeFor(problems, `${macHost} is ${macUser}@${macAddress} with strict host key checking`,
        `Edit ~/.ssh/config so Host ${macHost} has HostName ${macAddress}, User ${macUser} and StrictHostKeyChecking yes. Both ${macAddress} and the Unraid host .172 must be Static leases in the Fios router.`);
    }],
    ["host-key", async () => {
      const result = await runProbe(["ssh-keygen", "-F", macAddress]);
      return result.exitCode === 0
        ? pass(`known_hosts has a key for ${macAddress}`)
        : { status: "fail", detail: `known_hosts has no key for ${macAddress}`, fix: `Add the Mac's verified host key to ~/.ssh/known_hosts (compare its fingerprint on the Mac first)` };
    }],
    ["egress-rule", async () => {
      const script = await host.readTextFile(egressScriptPath);
      const problems = script === undefined ? [`${egressScriptPath} does not exist`] : findEgressRuleProblems(script);
      return outcomeFor(problems, `${egressScriptPath} allows ${macAddress}:22 inside ${egressChain} before its REJECT rules; the live chain needs root to inspect: sudo iptables -S ${egressChain}`,
        `Put the exception inside ${egressChain} before its REJECT rules, not in OUTPUT, then run the script as root`);
    }],
    ["mac-reachable", async () => macProbe.outcome],
    ["forced-command", async () => {
      const result = await runProbe(["ssh", "-T", "-o", "BatchMode=yes", macHost, "true"], forcedCommandTimeoutMs);
      return classifyForcedCommandExit(result);
    }],
    ["vm-install", async () => {
      const wrappers = await Promise.all(installedWrapperPaths.map(async (wrapperPath) =>
        findFilePermissionProblems(wrapperPath, await host.statEntry(wrapperPath, { followLinks: false }), { isDirectory: false })));
      const library = findFilePermissionProblems(installedLibraryPath, await host.statEntry(installedLibraryPath, { followLinks: true }), { isDirectory: true });
      return outcomeFor([...wrappers.flat(), ...library], "the wrappers and library are installed, root-owned and not writable by others",
        "Run sudo install/vm.sh from the admin clone");
    }],
    ["mcp-registered", async () => {
      const problems = [
        findClaudeRegistrationProblem(await host.readTextFile(path.join(home, ".claude.json"))),
        findCodexRegistrationProblem(await host.readTextFile(path.join(home, ".codex", "config.toml"))),
      ].filter((problem) => problem !== undefined);
      return outcomeFor(problems, `${mcpServerName} is registered for Claude Code and Codex`,
        `Run: sudo -u paseo claude mcp add --scope user ${mcpServerName} -- ${mcpCommandPath}\nand add to ~/.codex/config.toml:\n[mcp_servers.${mcpServerName}]\ncommand = "${mcpCommandPath}"`);
    }],
    ["no-managed-mcp", async () => {
      const isPresent = (await host.statEntry(managedMcpPath, { followLinks: false })) !== undefined;
      return isPresent
        ? { status: "fail", detail: `${managedMcpPath} exists`, fix: `Remove ${managedMcpPath}: it takes exclusive control of MCP servers, turns off Playwright and makes Claude Code exit with --mcp-config` }
        : pass(`${managedMcpPath} does not exist`);
    }],
    ["timers", async () => {
      const result = await runProbe(["systemctl", "is-active", ...timerUnits]);
      return outcomeFor(findInactiveTimers(result.stdout), "the reap and gc timers are active", "Run sudo install/vm.sh");
    }],
    ["dev-mode", async () =>
      host.env[devDispatchVariable] === undefined
        ? pass(`${devDispatchVariable} is not set`)
        : { status: "warn", detail: `${devDispatchVariable} is set: calls go through the development dispatch script`, fix: `Unset ${devDispatchVariable} once the forced command is installed` }],
  ];

  const vmChecks: DoctorCheck[] = [];
  for (const [name, check] of checks) {
    try {
      vmChecks.push({ name, ...(await check()) });
    } catch (error) {
      vmChecks.push({ name, status: "fail", detail: `could not check: ${error instanceof Error ? error.message : String(error)}`, fix: "Run the check's command by hand to see the error" });
    }
  }
  const macReport = await readMacChecks(node, macProbe, options.isInteractive);
  return { checks: [...vmChecks, ...macReport.checks], isMacUnreachable: macProbe.isUnreachable || macReport.isUnreachable };
}

/** Not retried: an interactive run shows permission prompts to the owner, who should not get them twice. */
async function readMacChecks(
  node: MacNode,
  macProbe: MacProbe,
  isInteractive: boolean,
): Promise<{ checks: DoctorCheck[]; isUnreachable: boolean }> {
  if (!macProbe.isAnswering) {
    return { checks: [], isUnreachable: false };
  }
  try {
    return { checks: (await node.macRun.doctor({ isInteractive })).checks, isUnreachable: false };
  } catch (error) {
    if (error instanceof MacUnreachableError) {
      return { checks: [], isUnreachable: true };
    }
    const detail = error instanceof Error ? error.message : String(error);
    return { checks: [{ name: "mac-doctor", status: "fail", detail, fix: "Run mac-run doctor on the Mac to see the error" }], isUnreachable: false };
  }
}
