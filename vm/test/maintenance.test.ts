import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { MacBusyError, MacUnreachableError } from "../src/core/errors.ts";
import type { MacNode } from "../src/core/jobs.ts";
import {
  classifyForcedCommandExit,
  decideGoneWorkspaces,
  drainUntilSafe,
  findClaudeRegistrationProblem,
  findCodexRegistrationProblem,
  findEgressRuleProblems,
  findFilePermissionProblems,
  findInactiveTimers,
  findSshAliasProblems,
  runCleanup,
  runDoctor,
  type EntryInfo,
  type HostProbes,
  type PathState,
  type ProbePath,
} from "../src/core/maintenance.ts";
import type { DoctorCheck, DrainResult, MacRunClient, WorkspaceSummary } from "../src/core/mac-run.ts";
import type { ProcessResult } from "../src/core/remote.ts";

const roots = ["/home/u/.paseo/worktrees", "/home/u/dev", "/home/u/projects"];

function workspace(id: string, sourcePath: string, client: "agent" | "ci" = "agent"): WorkspaceSummary {
  return { workspace_id: id, source_path: sourcePath, client, last_used_at: "" };
}

/** Everything in `states` has that state; any other path is present. */
function probeWith(states: Record<string, PathState>): ProbePath {
  return async (absolutePath) => states[absolutePath] ?? "present";
}

describe("decideGoneWorkspaces", () => {
  it("declaresAWorkspaceGoneWhenItsRootExistsAndItsSourceIsMissing", async () => {
    const decision = await decideGoneWorkspaces(
      [workspace("a", "/home/u/dev/gone"), workspace("b", "/home/u/dev/kept")],
      roots,
      probeWith({ "/home/u/dev/gone": "absent" }),
    );
    assert.deepEqual(decision, { goneWorkspaceIds: ["a"], warnings: [] });
  });

  it("doesNotDeclareGoneWhenTheAllowedRootIsMissing", async () => {
    const decision = await decideGoneWorkspaces(
      [workspace("a", "/home/u/dev/gone"), workspace("b", "/home/u/dev/kept")],
      roots,
      probeWith({ "/home/u/dev": "absent", "/home/u/dev/gone": "absent" }),
    );
    assert.deepEqual(decision.goneWorkspaceIds, []);
  });

  it("doesNotDeclareGoneWhenTheProbeFailsWithAnythingButMissing", async () => {
    const decision = await decideGoneWorkspaces(
      [workspace("a", "/home/u/dev/denied"), workspace("b", "/home/u/dev/kept")],
      roots,
      probeWith({ "/home/u/dev/denied": "unknown" }),
    );
    assert.deepEqual(decision.goneWorkspaceIds, []);
  });

  it("neverDeclaresCiWorkspacesGone", async () => {
    const decision = await decideGoneWorkspaces(
      [workspace("ci", "/home/u/dev/ci-checkout", "ci"), workspace("b", "/home/u/dev/kept")],
      roots,
      probeWith({ "/home/u/dev/ci-checkout": "absent" }),
    );
    assert.deepEqual(decision.goneWorkspaceIds, []);
  });

  it("neverDeclaresPathsOutsideTheAllowedRootsGone", async () => {
    const decision = await decideGoneWorkspaces(
      [
        workspace("a", "/Users/builder/actions-runner/_work/app"),
        workspace("b", "/home/u/devious/app"),
        workspace("c", "relative/path"),
        workspace("d", "/home/u/dev/kept"),
      ],
      roots,
      probeWith({ "/Users/builder/actions-runner/_work/app": "absent", "/home/u/devious/app": "absent", "relative/path": "absent" }),
    );
    assert.deepEqual(decision, { goneWorkspaceIds: [], warnings: [] });
  });

  it("skipsTheGoneRuleWithAWarningWhenEveryAgentWorkspaceLooksGone", async () => {
    const decision = await decideGoneWorkspaces(
      [workspace("a", "/home/u/dev/x"), workspace("b", "/home/u/projects/y"), workspace("ci", "/elsewhere", "ci")],
      roots,
      probeWith({ "/home/u/dev/x": "absent", "/home/u/projects/y": "absent" }),
    );
    assert.deepEqual(decision.goneWorkspaceIds, []);
    assert.equal(
      decision.warnings[0],
      "all 2 agent workspaces look gone; skipping the gone rule this run — check that ~/.paseo/worktrees, ~/dev and ~/projects are mounted",
    );
  });

  it("allowsTheOnlyAgentWorkspaceToBeGone", async () => {
    const decision = await decideGoneWorkspaces([workspace("a", "/home/u/dev/x")], roots, probeWith({ "/home/u/dev/x": "absent" }));
    assert.deepEqual(decision, { goneWorkspaceIds: ["a"], warnings: [] });
  });
});

interface FakeMacRun {
  node: MacNode;
  calls: { method: string; args: unknown[] }[];
  sleeps: number[];
}

function createNode(handlers: Partial<Record<keyof MacRunClient, (...args: any[]) => unknown>>, runProcess?: MacNode["runProcess"]): FakeMacRun {
  const calls: FakeMacRun["calls"] = [];
  const sleeps: number[] = [];
  let clock = 0;
  const macRun = new Proxy({}, {
    get: (_target, method: string) => async (...args: unknown[]) => {
      calls.push({ method, args });
      return handlers[method as keyof MacRunClient]?.(...args);
    },
  });
  const node: MacNode = {
    macRun: macRun as MacRunClient,
    remoteShell: ["ssh"],
    resultsRoot: "/results",
    runProcess: runProcess ?? (async () => processResult(0)),
    now: () => clock,
    sleep: async (ms) => {
      sleeps.push(ms);
      clock += ms;
    },
    home: "/home/u",
  };
  return { node, calls, sleeps };
}

function processResult(exitCode: number | null, stdout = "", timedOut = false): ProcessResult {
  return { exitCode, signal: null, stdout, stderr: "", timedOut };
}

const deadline = { deadlineMs: 120_000 };
const gcResult = { dry_run: false, schedule: "regular", free_bytes_before: 1, free_bytes_after: 2, actions: [], reports: [] };

describe("runCleanup", () => {
  const twoWorkspaces = { workspaces: [workspace("a", "/home/u/dev/gone"), workspace("b", "/home/u/dev/kept")] };
  const probe = probeWith({ "/home/u/dev/gone": "absent" });

  it("callsGcWithTheGoneWorkspacesAndTheSchedule", async () => {
    const { node, calls } = createNode({ workspaces: () => twoWorkspaces, gc: () => gcResult });

    const report = await runCleanup(node, { isDryRun: true, schedule: "nightly" }, deadline, probe);

    assert.deepEqual(calls.at(-1)?.args, [{ isDryRun: true, schedule: "nightly", goneWorkspaceIds: ["a"] }]);
    assert.deepEqual(report.goneWorkspaceIds, ["a"]);
  });

  it("retriesADryRunButNotARealRunWhenTheMacIsUnreachable", async () => {
    let attempts = 0;
    const flaky = () => {
      if (attempts++ === 0) throw new MacUnreachableError("down");
      return gcResult;
    };
    const dryRun = createNode({ workspaces: () => twoWorkspaces, gc: flaky });
    await runCleanup(dryRun.node, { isDryRun: true }, deadline, probe);
    assert.equal(dryRun.calls.filter((call) => call.method === "gc").length, 2);

    const realRun = createNode({ workspaces: () => twoWorkspaces, gc: () => { throw new MacUnreachableError("down"); } });
    await assert.rejects(
      runCleanup(realRun.node, { isDryRun: false }, deadline, probe),
      (error: Error) => error instanceof MacUnreachableError && /may still be running/.test(error.message),
    );
    assert.equal(realRun.calls.filter((call) => call.method === "gc").length, 1);
  });

  it("letsABusyGcErrorThrough", async () => {
    const { node } = createNode({ workspaces: () => twoWorkspaces, gc: () => { throw new MacBusyError("gc running"); } });
    await assert.rejects(runCleanup(node, { isDryRun: false }, deadline, probe), MacBusyError);
  });
});

describe("drainUntilSafe", () => {
  const status = (jobs: string[], isSafe: boolean): DrainResult => ({ draining: true, running_jobs: jobs, active_sessions: [], safe_to_restart: isSafe });

  it("pollsEvery30SecondsUntilSafeToRestart", async () => {
    const answers = [status(["j"], false), status(["j"], false), status([], true)];
    const { node, sleeps } = createNode({ drain: () => answers.shift() });
    const seen: DrainResult[] = [];

    const outcome = await drainUntilSafe(node, { onStatus: (drain) => seen.push(drain) }, () => deadline);

    assert.equal(outcome.wasInterrupted, false);
    assert.equal(outcome.finalStatus.safe_to_restart, true);
    assert.equal(seen.length, 3);
    assert.deepEqual(sleeps, [30_000, 30_000]);
  });

  it("alwaysAsksForDrainingNeverResuming", async () => {
    const { node, calls } = createNode({ drain: () => status([], true) });
    await drainUntilSafe(node, { onStatus: () => {} }, () => deadline);
    assert.deepEqual(calls.map((call) => call.args), [[{ isResume: false }]]);
  });

  it("stopsWaitingWhenInterrupted", async () => {
    const interruption = new AbortController();
    const { node } = createNode({ drain: () => status(["j"], false) });
    const outcome = await drainUntilSafe(
      node,
      { onStatus: () => interruption.abort(), interrupted: interruption.signal },
      () => deadline,
    );
    assert.equal(outcome.wasInterrupted, true);
  });
});

describe("doctor parsers", () => {
  const goodSshDump = "host mac-builder\nuser builder\nhostname 192.168.1.210\nport 22\nstricthostkeychecking true\n";

  it("acceptsTheExpectedSshAlias", () => {
    assert.deepEqual(findSshAliasProblems(goodSshDump), []);
  });

  it("namesEachWrongSshOption", () => {
    const problems = findSshAliasProblems("user root\nhostname 192.168.1.209\nstricthostkeychecking ask\n");
    assert.deepEqual(problems, [
      "hostname is 192.168.1.209, expected 192.168.1.210",
      "user is root, expected builder",
      "stricthostkeychecking is ask, expected true",
    ]);
  });

  it("namesAMissingSshOption", () => {
    assert.ok(findSshAliasProblems("hostname 192.168.1.210\nuser builder\n").includes("stricthostkeychecking is not set, expected true"));
  });

  const goodEgress = `#!/bin/sh
iptables -N PASEO-EGRESS
iptables -A PASEO-EGRESS -d 192.168.1.210/32 -p tcp --dport 22 -j ACCEPT
for N in 10.0.0.0/8 192.168.0.0/16; do iptables -A PASEO-EGRESS -d $N -j REJECT; done
iptables -I OUTPUT -m owner --uid-owner paseo -j PASEO-EGRESS
`;

  it("acceptsTheExceptionInsideTheChainBeforeItsRejectRules", () => {
    assert.deepEqual(findEgressRuleProblems(goodEgress), []);
    assert.deepEqual(findEgressRuleProblems(goodEgress.replace("-A PASEO-EGRESS -d 192", "-I PASEO-EGRESS -d 192")), []);
  });

  it("rejectsTheExceptionAfterTheRejectRules", () => {
    const lines = goodEgress.split("\n");
    const reordered = [lines[0], lines[1], lines[3], lines[2], lines[4]].join("\n");
    assert.match(findEgressRuleProblems(reordered)[0] ?? "", /comes after the first REJECT/);
  });

  it("rejectsAMissingExceptionAndACommentedOneAndAWrongPort", () => {
    for (const script of [
      goodEgress.replace(/.*192\.168\.1\.210.*\n/, ""),
      goodEgress.replace("iptables -A PASEO-EGRESS -d 192.168.1.210", "# iptables -A PASEO-EGRESS -d 192.168.1.210"),
      goodEgress.replace("--dport 22", "--dport 80"),
    ]) {
      assert.match(findEgressRuleProblems(script)[0] ?? "", /no ACCEPT rule/);
    }
  });

  it("rejectsAScriptThatAppendsTheMacToOutput", () => {
    const script = `${goodEgress}iptables -A OUTPUT -d 192.168.1.210 -p tcp --dport 22 -j ACCEPT\n`;
    assert.deepEqual(findEgressRuleProblems(script), ["a rule for 192.168.1.210 is added to OUTPUT"]);
  });

  it("onlyAcceptsAClaudeJsonWithTheMacNodeCommand", () => {
    const good = JSON.stringify({ mcpServers: { "mac-node": { command: "/usr/local/bin/mac-node-mcp" } } });
    assert.equal(findClaudeRegistrationProblem(good), undefined);
    assert.match(findClaudeRegistrationProblem(good.replace("/usr/local", "/tmp")) ?? "", /no mcpServers\["mac-node"\]/);
    assert.match(findClaudeRegistrationProblem("{}") ?? "", /no mcpServers/);
    assert.match(findClaudeRegistrationProblem("not json") ?? "", /not valid JSON/);
    assert.match(findClaudeRegistrationProblem(undefined) ?? "", /does not exist/);
  });

  it("onlyAcceptsACodexConfigWithTheCommandInsideTheMacNodeTable", () => {
    const good = `model = "x"\n\n[mcp_servers.other]\ncommand = "/bin/other"\n\n[mcp_servers.mac-node]\ncommand = "/usr/local/bin/mac-node-mcp"\n`;
    assert.equal(findCodexRegistrationProblem(good), undefined);
    assert.equal(findCodexRegistrationProblem(good.replace("mac-node]", 'mac-node"]').replace("servers.mac", 'servers."mac')), undefined);
    const commandInOtherTable = `[mcp_servers.mac-node]\nargs = []\n\n[mcp_servers.other]\ncommand = "/usr/local/bin/mac-node-mcp"\n`;
    assert.match(findCodexRegistrationProblem(commandInOtherTable) ?? "", /no \[mcp_servers.mac-node\] table/);
    assert.match(findCodexRegistrationProblem(undefined) ?? "", /does not exist/);
  });

  it("reportsEachInactiveTimer", () => {
    assert.deepEqual(findInactiveTimers("active\nactive\nactive\n"), []);
    assert.deepEqual(findInactiveTimers("active\ninactive\n"), ["mac-node-gc-nightly.timer is inactive", "mac-node-gc-weekly.timer is unknown"]);
  });

  it("checksOwnerAndWriteBitsOfInstalledFiles", () => {
    const file: EntryInfo = { uid: 0, mode: 0o100755, isDirectory: false };
    assert.deepEqual(findFilePermissionProblems("/f", file, { isDirectory: false }), []);
    assert.deepEqual(findFilePermissionProblems("/f", undefined, { isDirectory: false }), ["/f does not exist"]);
    assert.deepEqual(findFilePermissionProblems("/f", { ...file, uid: 1001 }, { isDirectory: false }), ["/f is owned by uid 1001, not root"]);
    assert.deepEqual(findFilePermissionProblems("/f", { ...file, mode: 0o100775 }, { isDirectory: false }), ["/f is writable by group or others (mode 775)"]);
    assert.deepEqual(findFilePermissionProblems("/f", { ...file, mode: 0o100757 }, { isDirectory: false }).length, 1);
    assert.deepEqual(findFilePermissionProblems("/f", file, { isDirectory: true }), ["/f is not a directory"]);
  });
});

describe("classifyForcedCommandExit", () => {
  it("passesOnExit126", () => {
    assert.equal(classifyForcedCommandExit({ exitCode: 126, timedOut: false }).status, "pass");
  });

  it("failsOnExit0BecauseAShellIsReachable", () => {
    assert.equal(classifyForcedCommandExit({ exitCode: 0, timedOut: false }).status, "fail");
  });

  it("warnsOnAnyOtherExitAndOnTimeout", () => {
    assert.equal(classifyForcedCommandExit({ exitCode: 255, timedOut: false }).status, "warn");
    assert.equal(classifyForcedCommandExit({ exitCode: null, timedOut: true }).status, "warn");
  });
});

describe("runDoctor", () => {
  const goodEgress = "iptables -A PASEO-EGRESS -d 192.168.1.210/32 -p tcp --dport 22 -j ACCEPT\niptables -A PASEO-EGRESS -d 10.0.0.0/8 -j REJECT\n";
  const installed: EntryInfo = { uid: 0, mode: 0o100755, isDirectory: false };
  const files: Record<string, string> = {
    "/usr/local/sbin/paseo-egress.sh": goodEgress,
    "/home/u/.claude.json": JSON.stringify({ mcpServers: { "mac-node": { command: "/usr/local/bin/mac-node-mcp" } } }),
    "/home/u/.codex/config.toml": '[mcp_servers.mac-node]\ncommand = "/usr/local/bin/mac-node-mcp"\n',
  };

  function healthyHost(overrides: Partial<HostProbes> = {}): HostProbes {
    return {
      env: {},
      readTextFile: async (filePath) => files[filePath],
      statEntry: async (entryPath) => {
        if (entryPath === "/etc/claude-code/managed-mcp.json") return undefined;
        return entryPath === "/usr/local/lib/mac-node" ? { ...installed, isDirectory: true, mode: 0o40755 } : installed;
      },
      ...overrides,
    };
  }

  function healthyProcesses(argv: readonly string[]): ProcessResult {
    const command = argv[0];
    if (command === "ssh" && argv[1] === "-G") return processResult(0, "hostname 192.168.1.210\nuser builder\nstricthostkeychecking true\n");
    if (command === "ssh-keygen") return processResult(0, "found");
    if (command === "ssh") return processResult(126);
    return processResult(0, "active\nactive\nactive\n");
  }

  const byName = (checks: DoctorCheck[]) => Object.fromEntries(checks.map((check) => [check.name, check]));

  it("passesEveryVmCheckOnAHealthyMachineAndAppendsTheMacChecks", async () => {
    const macCheck: DoctorCheck = { name: "disk", status: "pass", detail: "ok", fix: "" };
    const { node, calls } = createNode({ status: () => ({}), doctor: () => ({ checks: [macCheck] }) }, async (argv) => healthyProcesses(argv));

    const report = await runDoctor(node, healthyHost(), { isInteractive: true });

    assert.deepEqual(report.checks.map((check) => check.name), [
      "ssh-alias", "host-key", "egress-rule", "mac-reachable", "forced-command", "vm-install", "mcp-registered",
      "no-managed-mcp", "timers", "dev-mode", "disk",
    ]);
    assert.deepEqual(report.checks.filter((check) => check.status !== "pass"), []);
    assert.equal(report.isMacUnreachable, false);
    assert.deepEqual(calls.find((call) => call.method === "doctor")?.args, [{ isInteractive: true }]);
  });

  it("runsTheForcedCommandCheckWithPlainSsh", async () => {
    const argvs: string[][] = [];
    const { node } = createNode({ status: () => ({}), doctor: () => ({ checks: [] }) }, async (argv) => {
      argvs.push([...argv]);
      return healthyProcesses(argv);
    });
    await runDoctor(node, healthyHost({ env: { MAC_NODE_DEV_DISPATCH: "x/dispatch" } }), { isInteractive: false });
    assert.ok(argvs.some((argv) => argv.join(" ") === "ssh -T -o BatchMode=yes mac-builder true"));
  });

  it("failsTheMacReachableCheckSkipsMacChecksAndFlagsUnreachable", async () => {
    const { node, calls } = createNode({ status: () => { throw new MacUnreachableError("Network is unreachable"); } }, async (argv) => healthyProcesses(argv));

    const report = await runDoctor(node, healthyHost(), { isInteractive: false });

    assert.equal(byName(report.checks)["mac-reachable"]?.status, "fail");
    assert.equal(report.isMacUnreachable, true);
    assert.equal(calls.some((call) => call.method === "doctor"), false);
    assert.equal(report.checks.length, 10);
  });

  it("flagsUnreachableWhenTheMacDropsDuringItsOwnChecks", async () => {
    const { node } = createNode({ status: () => ({}), doctor: () => { throw new MacUnreachableError("down"); } }, async (argv) => healthyProcesses(argv));
    const report = await runDoctor(node, healthyHost(), { isInteractive: false });
    assert.equal(report.isMacUnreachable, true);
  });

  it("reportsProblemsWithFixes", async () => {
    const host = healthyHost({
      env: { MAC_NODE_DEV_DISPATCH: "x" },
      readTextFile: async () => undefined,
      statEntry: async () => ({ ...installed, uid: 1001 }),
    });
    const { node } = createNode({ status: () => ({}), doctor: () => ({ checks: [] }) }, async (argv) => {
      if (argv[0] === "ssh-keygen") return processResult(1);
      if (argv[0] === "ssh" && argv[1] !== "-G") return processResult(0);
      return healthyProcesses(argv);
    });

    const checks = byName((await runDoctor(node, host, { isInteractive: false })).checks);

    for (const name of ["host-key", "egress-rule", "forced-command", "vm-install", "mcp-registered", "no-managed-mcp"]) {
      assert.equal(checks[name]?.status, "fail", name);
      assert.notEqual(checks[name]?.fix, "", name);
    }
    assert.equal(checks["dev-mode"]?.status, "warn");
    assert.equal(checks["ssh-alias"]?.status, "pass");
  });

  it("turnsAProbeThatThrowsIntoAFailedCheck", async () => {
    const { node } = createNode({ status: () => ({}), doctor: () => ({ checks: [] }) }, async (argv) => {
      if (argv[0] === "systemctl") throw new Error("cannot start systemctl: ENOENT");
      return healthyProcesses(argv);
    });
    const checks = byName((await runDoctor(node, healthyHost(), { isInteractive: false })).checks);
    assert.equal(checks.timers?.status, "fail");
    assert.match(checks.timers?.detail ?? "", /cannot start systemctl/);
  });

  it("showsAMacDoctorFailureAsACheck", async () => {
    const { node } = createNode({ status: () => ({}), doctor: () => { throw new Error("mac-run doctor crashed"); } }, async (argv) => healthyProcesses(argv));
    const report = await runDoctor(node, healthyHost(), { isInteractive: false });
    assert.deepEqual(report.checks.at(-1)?.name, "mac-doctor");
    assert.equal(report.isMacUnreachable, false);
  });
});
