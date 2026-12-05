import type express from "express";

export interface QuotaRpcClient {
  rpc: (
    fn: string,
    args: { p_user_id: string }
  ) => PromiseLike<{ data: unknown; error: { code?: string; message?: string } | null }>;
}

export interface QuotaCheckOutcome {
  allow: boolean;
  status?: number;
  retryAfter?: string;
  body?: { error: string };
  devBypassReason?: string;
}

const MISSING_RPC_CODES = new Set(["PGRST202", "42883"]);

/**
 * Evaluates the result of `consume_ai_quota`.
 * In production (`nodeEnv === "production"`), ANY error fails closed with HTTP 503.
 * Only explicit local development may bypass when the quota RPC itself is missing (PGRST202 / 42883).
 */
export function evaluateAiQuotaRpc({
  data,
  error,
  threw,
  nodeEnv = process.env.NODE_ENV,
}: {
  data?: unknown;
  error?: { code?: string; message?: string } | null;
  threw?: unknown;
  nodeEnv?: string;
}): QuotaCheckOutcome {
  const isProd = nodeEnv === "production";

  if (threw !== undefined) {
    return {
      allow: false,
      status: 503,
      body: { error: "AI service temporarily unavailable." },
    };
  }

  if (error) {
    const isExactMissingRpc = Boolean(error.code && MISSING_RPC_CODES.has(error.code));
    if (!isProd && isExactMissingRpc) {
      return {
        allow: true,
        devBypassReason: error.code,
      };
    }
    return {
      allow: false,
      status: 503,
      body: { error: "AI service temporarily unavailable." },
    };
  }

  if (data !== true) {
    return {
      allow: false,
      status: 429,
      retryAfter: "60",
      body: { error: "AI request limit reached. Try again in a minute." },
    };
  }

  return { allow: true };
}

export function createAiAccountLimiter(supabaseAdmin: QuotaRpcClient) {
  return async (
    req: express.Request & { user?: { id: string } },
    res: express.Response,
    next: express.NextFunction
  ) => {
    try {
      const { data, error } = await supabaseAdmin.rpc("consume_ai_quota", {
        p_user_id: req.user!.id,
      });

      const outcome = evaluateAiQuotaRpc({ data, error });
      if (outcome.allow) {
        if (outcome.devBypassReason) {
          console.warn(
            `[aiAccountLimiter] Dev bypass on missing quota RPC (${outcome.devBypassReason}).`
          );
        }
        return next();
      }

      if (error) {
        console.error("[aiAccountLimiter] Quota check failed:", error.code || error.message);
      }
      if (outcome.retryAfter) {
        res.setHeader("Retry-After", outcome.retryAfter);
      }
      return res.status(outcome.status ?? 503).json(outcome.body);
    } catch (err) {
      console.error("[aiAccountLimiter] Unexpected error:", err);
      const outcome = evaluateAiQuotaRpc({ threw: err });
      return res.status(outcome.status ?? 503).json(outcome.body);
    }
  };
}
