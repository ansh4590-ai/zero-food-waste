import test from "node:test";
import assert from "node:assert/strict";
import {
  handleStaleTaskCleanup,
  isValidCronAuthorization,
} from "../../server/cleanupStaleTasks.ts";

test("cleanup: returns 200 and payload when auto_expire_stale_tasks succeeds", async () => {
  const res = await handleStaleTaskCleanup({
    rpc: async (fn: string) => {
      assert.equal(fn, "auto_expire_stale_tasks");
      return { data: { success: true, expired_count: 2 }, error: null };
    },
  });

  assert.equal(res.status, 200);
  assert.deepEqual(res.body, { success: true, expired_count: 2 });
});

test("cleanup: returns 500 when RPC returns logical success: false without transport error", async () => {
  const res = await handleStaleTaskCleanup({
    rpc: async () => ({
      data: { success: false, error: "deadlock detected" },
      error: null,
    }),
  });

  assert.equal(res.status, 500);
  assert.deepEqual(res.body, { success: false, error: "Task cleanup failed" });
});

test("cleanup: returns 500 when RPC returns null data without error", async () => {
  const res = await handleStaleTaskCleanup({
    rpc: async () => ({ data: null, error: null }),
  });

  assert.equal(res.status, 500);
  assert.deepEqual(res.body, { success: false, error: "Task cleanup failed" });
});

test("cleanup: returns 500 when RPC returns a transport error", async () => {
  const res = await handleStaleTaskCleanup({
    rpc: async () => ({
      data: null,
      error: { message: "connection timeout" },
    }),
  });

  assert.equal(res.status, 500);
  assert.deepEqual(res.body, { success: false, error: "Task cleanup failed" });
});

test("cleanup: returns 500 when RPC throws an unexpected error", async () => {
  const res = await handleStaleTaskCleanup({
    rpc: async () => {
      throw new Error("socket hang up");
    },
  });

  assert.equal(res.status, 500);
  assert.deepEqual(res.body, { success: false, error: "Task cleanup failed" });
});

test("cleanup auth: validates Bearer CRON_SECRET in constant time", () => {
  assert.equal(isValidCronAuthorization(undefined, "secret-123"), false);
  assert.equal(isValidCronAuthorization("Bearer secret-123", undefined), false);
  assert.equal(isValidCronAuthorization("secret-123", "secret-123"), false);
  assert.equal(isValidCronAuthorization("Bearer wrong", "secret-123"), false);
  assert.equal(isValidCronAuthorization("Bearer secret-123", "secret-123"), true);
  assert.equal(isValidCronAuthorization("bearer secret-123", "secret-123"), true);
});
