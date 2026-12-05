const UUID_REGEX = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export interface RpcClient {
  rpc: (
    fn: string,
    args?: Record<string, unknown>
  ) => PromiseLike<{ data: unknown; error: unknown }>;
}

/**
 * Normalizes the JSON payload returned by `verify_qr_token` while preserving
 * structured safety rejection metadata (`code`, `unsafeHandoffRequired`, `taskId`).
 */
export function formatVerifyQrResult(data: unknown): {
  status: number;
  verified: boolean;
  retryAfter?: string;
  body: Record<string, unknown>;
} {
  const payload =
    data && typeof data === "object" ? (data as Record<string, unknown>) : null;

  if (payload?.success === true) {
    return {
      status: 200,
      verified: true,
      body: {
        success: true,
        newStatus: payload.new_status,
        taskId: payload.task_id,
        type: payload.type,
      },
    };
  }

  const isRateLimited = payload?.code === "RATE_LIMITED";
  const retrySeconds =
    typeof payload?.retry_after === "number" && Number.isFinite(payload.retry_after)
      ? String(Math.max(1, Math.ceil(payload.retry_after)))
      : undefined;

  return {
    status: isRateLimited ? 429 : 400,
    verified: false,
    ...(isRateLimited ? { retryAfter: retrySeconds || "60" } : {}),
    body: {
      success: false,
      error:
        typeof payload?.error === "string" && payload.error.trim()
          ? payload.error
          : "Verification failed",
      ...(typeof payload?.code === "string" ? { code: payload.code } : {}),
      ...(payload?.unsafe_handoff_required === true
        ? { unsafeHandoffRequired: true }
        : {}),
      ...(typeof payload?.task_id === "string" ? { taskId: payload.task_id } : {}),
    },
  };
}

export type DisposalStage = "quarantined" | "disposal_planned" | "disposal_completed";
const ALLOWED_DISPOSAL_STAGES = new Set<DisposalStage>([
  "quarantined",
  "disposal_planned",
  "disposal_completed",
]);

export interface UnsafeHandoffParams {
  client: RpcClient;
  taskId: string;
  volunteerId: string;
  reason: unknown;
  notes?: unknown;
  disposalConfirmed: unknown;
  disposalStage?: unknown;
}

/**
 * Validates and executes the `report_unsafe_food_handoff` workflow so volunteers
 * can safely close pickup or in-transit tasks when food expires or spoils.
 */
export async function handleReportUnsafeHandoff({
  client,
  taskId,
  volunteerId,
  reason,
  notes,
  disposalConfirmed,
  disposalStage,
}: UnsafeHandoffParams): Promise<{ status: number; body: Record<string, unknown> }> {
  if (!UUID_REGEX.test(taskId)) {
    return { status: 400, body: { success: false, error: "Invalid taskId format" } };
  }

  if (typeof reason !== "string" || !reason.trim()) {
    return {
      status: 400,
      body: { success: false, error: "A food safety reason is required" },
    };
  }

  if (disposalConfirmed !== true) {
    return {
      status: 400,
      body: {
        success: false,
        error: "Confirmation of safe disposal / non-distribution is required",
      },
    };
  }

  let validatedStage: DisposalStage | undefined;
  if (disposalStage !== undefined) {
    const cleanStage = typeof disposalStage === "string" ? disposalStage.trim().toLowerCase() : "";
    if (!ALLOWED_DISPOSAL_STAGES.has(cleanStage as DisposalStage)) {
      return {
        status: 400,
        body: {
          success: false,
          error: "Invalid disposal stage. Use quarantined, disposal_planned, or disposal_completed.",
        },
      };
    }
    validatedStage = cleanStage as DisposalStage;
  }

  const rpcArgs: Record<string, unknown> = {
    p_task_id: taskId,
    p_volunteer_id: volunteerId,
    p_reason: reason.trim(),
    p_notes: typeof notes === "string" && notes.trim() ? notes.trim() : null,
    p_disposal_confirmed: true,
  };
  if (validatedStage) {
    rpcArgs.p_disposal_stage = validatedStage;
  }

  const { data, error } = await client.rpc("report_unsafe_food_handoff", rpcArgs);

  if (error) {
    console.error("report_unsafe_food_handoff RPC error:", error);
    return { status: 500, body: { success: false, error: "Internal server error" } };
  }

  const payload =
    data && typeof data === "object" ? (data as Record<string, unknown>) : null;

  if (payload?.success === true) {
    return { status: 200, body: payload };
  }

  return {
    status: 400,
    body: {
      success: false,
      error:
        typeof payload?.error === "string" && payload.error.trim()
          ? payload.error
          : "Failed to record unsafe food handoff",
    },
  };
}
