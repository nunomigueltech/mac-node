import * as fs from "node:fs/promises";
import * as path from "node:path";
import { MacNodeError, WorkspaceBusyError } from "../core/errors.ts";
import type { FetchedResults } from "../core/jobs.ts";

export interface ImageContent {
  type: "image";
  data: string;
  mimeType: "image/jpeg";
}

export function toolSuccess(output: object, images: ImageContent[] = []) {
  return {
    content: [{ type: "text" as const, text: JSON.stringify(output, null, 2) }, ...images],
    structuredContent: output as Record<string, unknown>,
  };
}

type ToolSuccess = ReturnType<typeof toolSuccess>;

export type JobResultsOutput = ReturnType<typeof describeResults>;

/** A job's results as mac_results and mac_wait report them. */
export function describeResults({ results, ...downloaded }: FetchedResults) {
  return {
    job_id: results.job_id,
    workspace_id: results.workspace_id,
    state: results.state,
    outcome: results.outcome,
    exit_code: results.exit_code,
    message: results.message,
    summary: results.summary,
    local_results_dir: downloaded.localResultsDirectory,
    failure_screenshots: downloaded.failureScreenshots,
    failure_previews: downloaded.failurePreviews,
  };
}

/**
 * The failure previews as images. The test job wrote the results folder, so only a regular file that really is inside
 * it is read: a link or a FIFO there must not make the server return another file or hang. Others are skipped; the
 * text result still lists their paths.
 */
export async function readPreviewImages({ local_results_dir: directory, failure_previews: previewPaths }: JobResultsOutput) {
  const images: ImageContent[] = [];
  if (directory === undefined) return images;
  for (const previewPath of previewPaths) {
    try {
      if (!(await isRegularFileInside(directory, previewPath))) continue;
      const bytes = await fs.readFile(previewPath);
      images.push({ type: "image", data: bytes.toString("base64"), mimeType: "image/jpeg" });
    } catch {
      continue;
    }
  }
  return images;
}

async function isRegularFileInside(directory: string, filePath: string): Promise<boolean> {
  const stats = await fs.lstat(filePath);
  if (!stats.isFile()) return false;
  return (await fs.realpath(filePath)).startsWith(`${await fs.realpath(directory)}${path.sep}`);
}

export function toolFailure(error: unknown) {
  const output =
    error instanceof WorkspaceBusyError
      ? { error: error.code, message: error.message, job_id: error.jobId }
      : error instanceof MacNodeError
        ? { error: error.code, message: error.message }
        : { error: "internal", message: error instanceof Error ? error.message : String(error) };
  return { ...toolSuccess(output), isError: true };
}

/** Turns anything the handler throws into an `isError` tool result; `present` shapes the success result. */
export function respondTo<Input, Output extends object, Context = unknown>(
  handler: (input: Input, context: Context) => Promise<Output>,
  present: (output: Output) => ToolSuccess | Promise<ToolSuccess> = (output) => toolSuccess(output),
) {
  return async (input: Input, context: Context) => {
    try {
      return await present(await handler(input, context));
    } catch (error) {
      return toolFailure(error);
    }
  };
}
