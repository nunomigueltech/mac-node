import * as path from "node:path";
import { Client } from "@modelcontextprotocol/client";
import { StdioClientTransport } from "@modelcontextprotocol/client/stdio";

const serverPath = path.resolve(import.meta.dirname, "../src/mcp/main.ts");
const terminalStates = ["finished", "failed", "cancelled"];

interface ToolOutcome {
  output: Record<string, unknown>;
  isError: boolean;
}

function printWithTimestamp(label: string, value: unknown): void {
  console.log(`--- ${new Date().toISOString()} ${label}`);
  console.log(typeof value === "string" ? value : JSON.stringify(value, null, 2));
}

async function callTool(client: Client, name: string, args: Record<string, unknown>): Promise<ToolOutcome> {
  const response = await client.callTool({ name, arguments: args });
  return { output: (response.structuredContent ?? {}) as Record<string, unknown>, isError: response.isError === true };
}

function summariseLog(output: Record<string, unknown>): Record<string, unknown> {
  const { log, ...rest } = output;
  const lines = String(log ?? "").split("\n").filter((line) => line.trim() !== "");
  return { ...rest, log_lines: lines.length, log_tail: lines.slice(-3) };
}

async function followJobToEnd(client: Client, jobId: string, waitSeconds: number): Promise<boolean> {
  while (true) {
    const poll = await callTool(client, "mac_job", { job_id: jobId, wait_seconds: waitSeconds });
    printWithTimestamp("mac_job", summariseLog(poll.output));
    if (poll.isError) return false;
    if (terminalStates.includes(String(poll.output.state))) return true;
  }
}

async function drive(toolName: string, args: Record<string, unknown>, waitSeconds: number): Promise<boolean> {
  const client = new Client({ name: "drive-mcp", version: "0.0.0" });
  await client.connect(new StdioClientTransport({ command: "node", args: [serverPath], env: process.env as Record<string, string> }));
  try {
    const tools = await client.listTools();
    printWithTimestamp("tools", tools.tools.map((tool) => tool.name));

    const first = await callTool(client, toolName, args);
    printWithTimestamp(toolName, first.output);
    if (first.isError) return false;
    if (toolName !== "mac_build" && toolName !== "mac_test") return true;

    const jobId = String(first.output.job_id);
    if (!(await followJobToEnd(client, jobId, waitSeconds))) return false;
    const results = await callTool(client, "mac_results", { job_id: jobId });
    printWithTimestamp("mac_results", results.output);
    return !results.isError;
  } finally {
    await client.close();
  }
}

const [toolName, argumentsJson = "{}", waitSecondsText = "60"] = process.argv.slice(2);
if (toolName === undefined) {
  console.error("Usage: node scripts/drive-mcp.ts <tool> '<json arguments>' [mac_job wait_seconds, default 60]");
  process.exit(1);
}
process.exit((await drive(toolName, JSON.parse(argumentsJson), Number(waitSecondsText))) ? 0 : 1);
