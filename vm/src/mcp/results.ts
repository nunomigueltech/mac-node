import { MacNodeError, WorkspaceBusyError } from "../core/errors.ts";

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
export function respondTo<Input, Output extends object>(
  handler: (input: Input) => Promise<Output>,
  present: (output: Output) => ToolSuccess | Promise<ToolSuccess> = (output) => toolSuccess(output),
) {
  return async (input: Input) => {
    try {
      return await present(await handler(input));
    } catch (error) {
      return toolFailure(error);
    }
  };
}
