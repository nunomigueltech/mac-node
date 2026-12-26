import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import * as fs from "node:fs/promises";
import * as os from "node:os";
import * as path from "node:path";
import { after, before, it } from "node:test";
import { Client, InMemoryTransport } from "@modelcontextprotocol/client";
import type { MacNode } from "../src/core/jobs.ts";
import { createMacRunClient } from "../src/core/mac-run.ts";
import { createMacNodeServer } from "../src/mcp/main.ts";
import { readPreviewImages, type JobResultsOutput } from "../src/mcp/results.ts";

const workspaceId = "0123456789abcdef";
const jobId = "20260101-000000-abcdef";
const jpegBase64 = Buffer.from([0xff, 0xd8, 0xff, 0xd9]).toString("base64");

let home: string;

before(async () => {
  home = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), "mcp-results-test-")));
});

after(async () => {
  await fs.rm(home, { recursive: true, force: true });
});

it("macResultsAttachesReadablePreviewsAsImagesAndSkipsMissingOnes", async () => {
  const directory = path.join(home, "results", workspaceId, jobId);
  await fs.mkdir(path.join(directory, "attachments", "previews"), { recursive: true });
  await fs.writeFile(path.join(directory, "attachments", "previews", "1.jpg"), Buffer.from(jpegBase64, "base64"));
  const results = {
    job_id: jobId,
    workspace_id: workspaceId,
    state: "failed",
    message: "A system dialog is on the desktop",
    results_directory: "dir",
    summary: {
      failures: [], build_errors: [], log_excerpt: [], failure_screenshots: [],
      failure_previews: ["attachments/previews/1.jpg", "attachments/previews/2.jpg"],
    },
  };
  const node = {
    macRun: createMacRunClient(async () => JSON.stringify(results)),
    remoteShell: ["ssh"],
    resultsRoot: path.join(home, "results"),
    runProcess: async () => ({ exitCode: 0, signal: null, stdout: "", stderr: "", timedOut: false }),
    now: Date.now,
    sleep: async () => {},
    home,
  } as MacNode;
  const [clientTransport, serverTransport] = InMemoryTransport.createLinkedPair();
  const client = new Client({ name: "results-test", version: "0.0.0" });
  await createMacNodeServer(node).connect(serverTransport);
  await client.connect(clientTransport);

  const response = await client.callTool({ name: "mac_results", arguments: { job_id: jobId } });

  const content = response.content as { type: string; data?: string; mimeType?: string }[];
  assert.deepEqual(content.map((block) => block.type), ["text", "image"]);
  assert.equal(content[1]?.data, jpegBase64);
  assert.equal(content[1]?.mimeType, "image/jpeg");
  const structured = response.structuredContent as { failure_previews: string[]; message: string };
  assert.equal(structured.message, "A system dialog is on the desktop");
  assert.equal(structured.failure_previews.length, 2);
  await client.close();
});

it("readPreviewImagesSkipsLinksFifosAndFilesOutsideTheResultsFolder", async () => {
  const directory = path.join(home, "previews");
  const outside = path.join(home, "outside");
  await fs.mkdir(directory);
  await fs.mkdir(outside);
  const preview = (name: string) => path.join(directory, name);
  await fs.writeFile(path.join(outside, "secret"), "secret");
  await fs.writeFile(preview("1.jpg"), Buffer.from(jpegBase64, "base64"));
  await fs.symlink(path.join(outside, "secret"), preview("link.jpg"));
  await fs.symlink(outside, preview("linked-folder"));
  execFileSync("mkfifo", [preview("fifo.jpg")]);

  const images = await readPreviewImages({
    local_results_dir: directory,
    failure_previews: [preview("link.jpg"), preview("linked-folder/secret"), preview("fifo.jpg"), path.join(outside, "secret"), preview("1.jpg")],
  } as JobResultsOutput);

  assert.deepEqual(images.map((image) => image.data), [jpegBase64]);
});
