import assert from "node:assert/strict";
import { test } from "node:test";
import { InternalError, MacUnreachableError } from "../src/core/errors.ts";
import { retryWhileUnreachable } from "../src/core/retry.ts";

function createFakeClock() {
  const clock = {
    nowMs: 0,
    sleeps: [] as number[],
    now: () => clock.nowMs,
    sleep: async (ms: number) => {
      clock.sleeps.push(ms);
      clock.nowMs += ms;
    },
  };
  return clock;
}

function failTimes(failureCount: number) {
  let callCount = 0;
  return async () => {
    callCount++;
    if (callCount <= failureCount) {
      throw new MacUnreachableError("down");
    }
    return callCount;
  };
}

test("waitsTwoFourEightSixteenThenThirtySecondsBetweenAttempts", async () => {
  const clock = createFakeClock();

  const attempts = await retryWhileUnreachable(failTimes(7), { deadlineMs: 1_000_000, ...clock });

  assert.equal(attempts, 8);
  assert.deepEqual(clock.sleeps, [2000, 4000, 8000, 16000, 30000, 30000, 30000]);
});

test("neverSleepsPastTheDeadlineAndRethrowsTheLastUnreachableError", async () => {
  const clock = createFakeClock();
  const seenReasons: string[] = [];

  await assert.rejects(
    retryWhileUnreachable(failTimes(100), {
      deadlineMs: 10_000,
      onUnreachable: (error) => seenReasons.push(error.reason),
      ...clock,
    }),
    MacUnreachableError,
  );

  assert.deepEqual(clock.sleeps, [2000, 4000, 4000]);
  assert.equal(clock.nowMs, 10_000);
  assert.equal(seenReasons.length, 4);
});

test("doesNotRetryOtherErrors", async () => {
  const clock = createFakeClock();
  let callCount = 0;

  await assert.rejects(
    retryWhileUnreachable(
      async () => {
        callCount++;
        throw new InternalError("bug");
      },
      { deadlineMs: 1_000_000, ...clock },
    ),
    InternalError,
  );

  assert.equal(callCount, 1);
  assert.deepEqual(clock.sleeps, []);
});
