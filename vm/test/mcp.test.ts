import assert from "node:assert/strict";
import * as fs from "node:fs/promises";
import * as os from "node:os";
import * as path from "node:path";
import { after, before, describe, it } from "node:test";
import { Client } from "@modelcontextprotocol/client";
import { StdioClientTransport } from "@modelcontextprotocol/client/stdio";

const serverPath = path.resolve(import.meta.dirname, "../src/mcp/main.ts");
const jobJson = JSON.stringify({
  job_id: "20260101-000000-abcdef",
  state: "building",
  message: "Building",
  updated_at: "2026-01-01T00:00:00Z",
  log: "a\nb\n",
  log_offset: 4,
  log_truncated: false,
});
const unreachableMessage = "ssh: connect to host 192.168.1.210 port 22: Network is unreachable";

let tempDir: string;
let modeFile: string;
let client: Client;

/** The fake ssh behaves as the Mac according to the first word in the mode file. */
const fakeSsh = (modePath: string) => `#!/bin/sh
case "$(cat '${modePath}')" in
  unreachable) echo '${unreachableMessage}' >&2; exit 255 ;;
  job) printf '%s\n' '${jobJson}' ;;
esac
`;

async function setMacMode(mode: "unreachable" | "job"): Promise<void> {
  await fs.writeFile(modeFile, mode);
}

async function callTool(name: string, args: Record<string, unknown>) {
  const response = await client.callTool({ name, arguments: args });
  return { isError: response.isError === true, output: response.structuredContent as Record<string, unknown> };
}

before(async () => {
  tempDir = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), "mcp-test-")));
  const binDir = path.join(tempDir, "bin");
  modeFile = path.join(tempDir, "mode");
  await fs.mkdir(binDir);
  await fs.mkdir(path.join(tempDir, "home", "dev"), { recursive: true });
  await fs.writeFile(path.join(binDir, "ssh"), fakeSsh(modeFile), { mode: 0o755 });
  await setMacMode("unreachable");

  const env = {
    PATH: `${binDir}${path.delimiter}${process.env.PATH}`,
    HOME: path.join(tempDir, "home"),
  };
  client = new Client({ name: "mcp-test", version: "0.0.0" });
  await client.connect(new StdioClientTransport({ command: process.execPath, args: [serverPath], env }));
});

after(async () => {
  await client.close();
  await fs.rm(tempDir, { recursive: true, force: true });
});

describe("mac-node-mcp server", () => {
  it("lists exactly the six tools", async () => {
    const { tools } = await client.listTools();

    assert.deepEqual(tools.map((tool) => tool.name).sort(), [
      "mac_build",
      "mac_cancel",
      "mac_job",
      "mac_results",
      "mac_status",
      "mac_test",
    ]);
  });

  it("rejects a build outside the allowed folders", async () => {
    const { isError, output } = await callTool("mac_build", { path: "/etc", platform: "macos" });

    assert.equal(isError, true);
    assert.equal(output.error, "path_not_allowed");
  });

  it("reports an unreachable Mac in mac_status without an error", async () => {
    await setMacMode("unreachable");

    const { isError, output } = await callTool("mac_status", {});

    assert.equal(isError, false);
    assert.deepEqual(output, { reachable: false, reason: unreachableMessage });
  });

  it("returns job state and log, then unreachable_retrying with the last known state", async () => {
    await setMacMode("job");
    const polled = await callTool("mac_job", { job_id: "20260101-000000-abcdef", wait_seconds: 0 });

    
    assert.equal(polled.isError, false);
    assert.equal(polled.output.state, "building");
    assert.equal(polled.output.log, "a\nb\n");

    await setMacMode("unreachable");
    const retrying = await callTool("mac_job", { job_id: "20260101-000000-abcdef", wait_seconds: 0 });

    assert.equal(retrying.isError, false);
    assert.equal(retrying.output.state, "unreachable_retrying");
    assert.equal(retrying.output.last_known_state, "building");
  });
});
