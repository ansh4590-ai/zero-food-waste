import crypto from "crypto";

export interface CleanupRpcClient {
  rpc: (fn: string) => PromiseLike<{ data: unknown; error: unknown }>;
}

/**
 * Validates `Authorization: Bearer <secret>` in constant time against CRON_SECRET.
 */
export function isValidCronAuthorization(
  authHeader: string | undefined,
  expectedSecret: string | undefined
): boolean {
  if (!authHeader || !expectedSecret) return false;
  const match = authHeader.match(/^Bearer\s+(.+)$/i);
  const provided = match?.[1]?.trim();
  if (!provided) return false;

  const providedBuf = Buffer.from(provided, "utf8");
  const expectedBuf = Buffer.from(expectedSecret, "utf8");
  if (providedBuf.byteLength !== expectedBuf.byteLength) {
    return false;
  }
  return crypto.timingSafeEqual(providedBuf, expectedBuf);
}

/**
 * Runs `auto_expire_stale_tasks` and converts both transport errors and logical
 * SQL `success: false` responses into a 500 response so callers never miss failures.
 */
export async function handleStaleTaskCleanup(
  supabaseAdmin: CleanupRpcClient
): Promise<{ status: number; body: Record<string, unknown> }> {
  try {
    const { data, error } = await supabaseAdmin.rpc("auto_expire_stale_tasks");
    const payload =
      data && typeof data === "object" ? (data as Record<string, unknown>) : null;

    if (error || payload?.success !== true) {
      console.error("Stale task cleanup failed:", error || data);
      return {
        status: 500,
        body: { success: false, error: "Task cleanup failed" },
      };
    }

    return { status: 200, body: payload };
  } catch (err: unknown) {
    console.error("Stale cleanup error:", err);
    return {
      status: 500,
      body: { success: false, error: "Task cleanup failed" },
    };
  }
}
