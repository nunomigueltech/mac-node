import { MacUnreachableError } from "./errors.ts";

const backoffDelaysMs = [2_000, 4_000, 8_000, 16_000];
const steadyDelayMs = 30_000;

export interface RetryOptions {
  /** Epoch milliseconds after which the last MacUnreachableError is rethrown. */
  deadlineMs: number;
  onUnreachable?: (error: MacUnreachableError) => void;
  now?: () => number;
  sleep?: (ms: number) => Promise<void>;
}

/** Calls operation again, with growing pauses, for as long as the Mac is unreachable and the deadline allows. */
export async function retryWhileUnreachable<Result>(
  operation: () => Promise<Result>,
  options: RetryOptions,
): Promise<Result> {
  const now = options.now ?? Date.now;
  const sleep = options.sleep ?? ((ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms)));

  for (let retryCount = 0; ; retryCount++) {
    try {
      return await operation();
    } catch (error) {
      if (!(error instanceof MacUnreachableError)) {
        throw error;
      }
      options.onUnreachable?.(error);
      const remainingMs = options.deadlineMs - now();
      if (remainingMs <= 0) {
        throw error;
      }
      const delayMs = backoffDelaysMs[retryCount] ?? steadyDelayMs;
      await sleep(Math.min(delayMs, remainingMs));
    }
  }
}
