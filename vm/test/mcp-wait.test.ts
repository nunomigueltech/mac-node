import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import * as fs from "node:fs/promises";
import * as os from "node:os";
import * as path from "node:path";
import { after, before, beforeEach, describe, it } from "node:test";
import { setTimeout as delay } from "node:timers/promises";
import { Client } from "@modelcontextprotocol/client";
import { StdioClientTransport } from "@modelcontextprotocol/client/stdio";

const serverPath = path.resolve(import.meta.dirname, "../src/mcp/main.ts");
const jobId = "20260101-000000-abcdef";
const openId = "20260101-000000-0000ff";
const jobJson = (state: string, id = jobId) =>
  JSON.stringify({ job_id: id, state, message: state, log: "", log_offset: 0, log_truncated: false });
const resultsJson = (extra: object) =>
  JSON.stringify({ job_id: jobId, workspace_id: "0123456789abcdef", state: "finished", outcome: "passed", summary: null, ...extra });

let tempDir: string;
let env: Record<string, string>;
let client: Client;

const file = (name: string) => path.join(tempDir, name);

/** The fake Mac: a running job answers each poll after 1 s; the job is finished when the "finished" file exists. */
const fakeSsh = () => `#!/bin/sh
echo $$ >> '${file("ssh-pids")}'
echo "$*" >> '${file("ssh-words")}'
case "$*" in
  *"'job'"*${openId}*) sleep 1; echo '${jobJson("testing", openId)}' ;;
  *"'job'"*) if [ -f '${file("finished")}' ]; then echo '${jobJson("finished")}'; else sleep 1; echo '${jobJson("testing")}'; fi ;;
  *"'results'"*) cat '${file("results")}' ;;
  *"'status'"*) echo '{"resources":[],"jobs":[],"sessions":[],"disk_free_bytes":0}' ;;
esac
`;

const readLines = async (name: string) => (await fs.readFile(file(name), "utf8")).split("\n").filter((line) => line !== "");

function isRunning(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

async function waitUntilMacIsAsked(): Promise<void> {
  while ((await readLines("ssh-words")).length === 0) await delay(50);
}

const callWait = (options?: { signal: AbortSignal }) =>
  client.callTool({ name: "mac_wait", arguments: { ids: [jobId] } }, { timeout: 60_000, ...options });

before(async () => {
  tempDir = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), "mcp-wait-test-")));
  await fs.mkdir(file("bin"));
  await fs.writeFile(file("bin/ssh"), fakeSsh(), { mode: 0o755 });
  await fs.writeFile(file("bin/rsync"), "#!/bin/sh\nexit 1\n", { mode: 0o755 });
  env = { PATH: `${file("bin")}${path.delimiter}${process.env.PATH}`, HOME: file("home") };
  client = new Client({ name: "mcp-wait-test", version: "0.0.0" });
  await client.connect(new StdioClientTransport({ command: process.execPath, args: [serverPath], env }));
});

beforeEach(async () => {
  await fs.rm(file("finished"), { force: true });
  await fs.writeFile(file("ssh-pids"), "");
  await fs.writeFile(file("ssh-words"), "");
});

after(async () => {
  await client.close();
  await fs.rm(tempDir, { recursive: true, force: true });
});

describe("mac_wait", () => {
  it("givesAFinishedJobWhatMacResultsGives", async () => {
    await fs.writeFile(file("finished"), "");
    await fs.writeFile(file("results"), resultsJson({ message: "Tests passed: 2" }));

    const waited = (await callWait()).structuredContent as { next?: string[]; items: object[] };
    const results = (await client.callTool({ name: "mac_results", arguments: { job_id: jobId } })).structuredContent as object;

    assert.equal(waited.next, undefined);
    assert.deepEqual(waited.items, [{ id: jobId, kind: "job", done: true, ...results }]);
  });

  it("listsOnlyTheOpenIdInNextAndHasNoTopLevelDone", async () => {
    await fs.writeFile(file("finished"), "");
    await fs.writeFile(file("results"), resultsJson({}));

    const response = await client.callTool({ name: "mac_wait", arguments: { ids: [jobId, openId] } });

    const output = response.structuredContent as Record<string, unknown>;
    assert.deepEqual(output.next, [openId]);
    assert.equal("done" in output, false);
  });

  it("reportsResultsPendingWithTheReasonWhenTheDownloadFails", async () => {
    await fs.writeFile(file("finished"), "");
    await fs.writeFile(file("results"), resultsJson({ results_directory: "results" }));

    const { structuredContent } = await callWait();

    const [item] = (structuredContent as { items: { results_pending?: boolean; message: string }[] }).items;
    assert.equal(item?.results_pending, true);
    assert.match(item?.message ?? "", /rsync failed with exit code 1.*call mac_results/);
  });

  it("letsMacStatusAnswerWhileItBlocks", async () => {
    const abort = new AbortController();
    const waiting = callWait({ signal: abort.signal });
    await waitUntilMacIsAsked();

    const status = await client.callTool({ name: "mac_status", arguments: {} });

    assert.equal((status.structuredContent as { reachable: boolean }).reachable, true);
    abort.abort();
    await assert.rejects(waiting);
  });

  it("stopsPollingWhenTheCallIsCancelled", async () => {
    const abort = new AbortController();
    const waiting = callWait({ signal: abort.signal });
    await waitUntilMacIsAsked();

    abort.abort();
    await assert.rejects(waiting);
    await delay(1_500);
    const callsAfterTheLastPoll = await readLines("ssh-words");
    await delay(1_500);

    assert.deepEqual(await readLines("ssh-words"), callsAfterTheLastPoll);
    assert.equal(callsAfterTheLastPoll.some((words) => words.includes("'cancel'")), false);
  });

  it("leavesNoProcessWhenStdinClosesDuringAWait", async () => {
    const server = spawn(process.execPath, [serverPath], { env, stdio: ["pipe", "pipe", "ignore"] });
    const send = (message: object) => server.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", ...message })}\n`);
    const clientInfo = { name: "claude-code", version: "0" };
    send({ id: 1, method: "initialize", params: { protocolVersion: "2025-11-25", capabilities: {}, clientInfo } });
    send({ method: "notifications/initialized" });
    send({ id: 2, method: "tools/call", params: { name: "mac_wait", arguments: { ids: [jobId] } } });
    await delay(2_000);
    const closedMs = Date.now();

    server.stdin.end();
    await once(server, "exit");

    assert.equal(Date.now() - closedMs < 2_500, true, `exited after ${Date.now() - closedMs} ms`);
    assert.deepEqual((await readLines("ssh-pids")).map(Number).filter(isRunning), []);
  });
});
