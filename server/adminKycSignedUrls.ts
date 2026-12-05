const UUID_REGEX = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export interface AdminSignedUrlDeps {
  userClient: {
    rpc: (fn: string, args: Record<string, unknown>) => PromiseLike<{ data: unknown; error: { message?: string } | null }>;
  };
  supabaseAdmin: {
    from: (table: string) => any;
    storage: {
      from: (bucket: string) => {
        createSignedUrl: (
          path: string,
          expiresIn: number
        ) => Promise<{ data: { signedUrl: string } | null; error: { message?: string } | null }>;
      };
    };
  };
}

/**
 * BUG-08: Requires verified `users.verify` admin permission and confirmed
 * synchronous `kyc_audit_logs` write BEFORE issuing private signed URLs.
 */
export async function issueAuditedKycSignedUrls(
  deps: AdminSignedUrlDeps,
  actorId: string,
  targetUserId: string
): Promise<{ status: number; body: Record<string, unknown> }> {
  if (!UUID_REGEX.test(targetUserId)) {
    return { status: 400, body: { error: "Invalid targetUserId format." } };
  }

  // 1. Verify permission atomically through PostgreSQL RBAC
  const { data: permitted, error: permErr } = await deps.userClient.rpc("has_permission", {
    user_id_param: actorId,
    target_permission: "users.verify",
  });

  if (permErr) {
    console.error("[admin/kyc/signed-urls] has_permission failed:", permErr);
    return { status: 503, body: { error: "Unable to verify administrator authorization right now." } };
  }
  if (permitted !== true) {
    return { status: 403, body: { error: "Forbidden: users.verify permission required." } };
  }

  // 2. Load target user's stored document keys via service role
  const { data: targetProfile, error: profileErr } = await deps.supabaseAdmin
    .from("profiles")
    .select("id, documents")
    .eq("id", targetUserId)
    .maybeSingle();

  if (profileErr) {
    console.error("[admin/kyc/signed-urls] profile query error:", profileErr);
    return { status: 500, body: { error: "Failed to fetch KYC document metadata." } };
  }
  if (!targetProfile) {
    return { status: 404, body: { error: "User profile not found." } };
  }

  const docs = (targetProfile.documents || {}) as Record<string, unknown>;
  const expectedPrefix = `verification/${targetUserId}/`;
  const validEntries: Array<["aadhaar" | "selfie" | "pan", string]> = [];

  for (const key of ["aadhaar", "selfie", "pan"] as const) {
    const val = docs[key];
    if (
      typeof val === "string" &&
      val.startsWith(expectedPrefix) &&
      !val.includes("..") &&
      !val.includes("\\")
    ) {
      validEntries.push([key, val]);
    }
  }

  if (validEntries.length === 0) {
    return { status: 200, body: { signedUrls: {} } };
  }

  // 3. Persist audit log BEFORE generating or returning signed URLs; fail closed on audit error!
  const { error: auditErr } = await deps.supabaseAdmin.from("kyc_audit_logs").insert({
    actor_id: actorId,
    target_user_id: targetUserId,
    action: "view_documents",
    metadata: {
      docs: validEntries.map(([key]) => key),
      source: "admin_signed_url_endpoint",
    },
  });

  if (auditErr) {
    console.error("[admin/kyc/signed-urls] mandatory audit insert failed:", auditErr);
    return {
      status: 503,
      body: { error: "Audit logging failed; document access blocked for security compliance." },
    };
  }

  // 4. Issue short-lived signed URLs (120 seconds)
  const signedUrls: Record<string, string> = {};
  for (const [key, docPath] of validEntries) {
    const { data: signed, error: signErr } = await deps.supabaseAdmin.storage
      .from("identity_docs")
      .createSignedUrl(docPath, 120);

    if (signErr || !signed?.signedUrl) {
      console.error(`[admin/kyc/signed-urls] createSignedUrl failed for ${key}:`, signErr);
      return { status: 500, body: { error: `Failed to generate signed URL for ${key}.` } };
    }
    signedUrls[key] = signed.signedUrl;
  }

  return { status: 200, body: { signedUrls } };
}
