import * as fs from "node:fs/promises";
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

/** Unreadable preview files are skipped: the text result still lists their paths. */
export async function readPreviewImages(previewPaths: string[]): Promise<ImageContent[]> {
  const images: ImageContent[] = [];
  for (const previewPath of previewPaths) {
    try {
      const bytes = await fs.readFile(previewPath);
      images.push({ type: "image", data: bytes.toString("base64"), mimeType: "image/jpeg" });
    } catch {
      continue;
    }
  }
  return images;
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
