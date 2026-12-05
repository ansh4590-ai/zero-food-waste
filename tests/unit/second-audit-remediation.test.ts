import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import {
  sanitizeClassificationMetrics,
  signFoodClassificationToken,
  verifyFoodClassificationToken,
} from "../../server/foodSafetyMetadata.ts";
import { processKycDeletionQueue } from "../../server/kycRetentionWorker.ts";
import { executeResumableAccountDeletion } from "../../server/accountDeletion.ts";
import { issueAuditedKycSignedUrls } from "../../server/adminKycSignedUrls.ts";
import { dispatchPendingNotificationDeliveries } from "../../server/notificationDispatcher.ts";
import { handleReportUnsafeHandoff } from "../../server/qrSafety.ts";

// ── BUG-01 & Migration Contract Checks ───────────────────────────────────────

test("BUG-01 / SQL contracts: migration patches fix CASE mismatch and enforce key safeguards", () => {
  const m2 = fs.readFileSync(
    path.join(process.cwd(), "supabase/migrations/20261205020000_security_and_kyc_remediation.sql"),
    "utf8"
  );
  assert.doesNotMatch(m2, /ELSE extracted_data->'id_last4'/);
  assert.match(m2, /ELSE extracted_data->>'id_last4'/);

  const m4 = fs.readFileSync(
    path.join(process.cwd(), "supabase/migrations/20261205040000_second_security_audit_remediation.sql"),
    "utf8"
  );
  assert.match(m4, /p_disposal_confirmed BOOLEAN DEFAULT FALSE/);
  assert.match(m4, /valid_notification_preferences/);
  assert.match(m4, /ON DELETE SET NULL/);
  assert.match(m4, /kyc_deletion_queue/);
  assert.match(m4, /account_deletion_jobs/);
  assert.match(m4, /support\.manage/);
  assert.match(m4, /protect_food_listing_safety_fields/);
  assert.match(m4, /is_listing_reactivable/);
});

// ── BUG-02: Durable KYC Storage Deletion Queue & Confirmation ────────────────

test("BUG-02: KYC retention worker preserves DB references on Storage failure and clears only on confirmed deletion", async () => {
  const completions: Array<{ id: string; success: boolean; error: string | null }> = [];
  let shouldFailStorage = true;

  const client = {
    rpc: async (fn: string, args?: Record<string, unknown>) => {
      if (fn === "purge_expired_kyc_artifacts") {
        return { data: { success: true, enqueued_storage_deletions: 1 }, error: null };
      }
      if (fn === "claim_kyc_deletion_jobs") {
        return {
          data: [
            {
              id: "job-1",
              user_id: "user-1",
              bucket_id: "identity_docs",
              object_path: "verification/user-1/aadhaar.jpg",
              doc_key: "aadhaar",
              reason: "retention_purge",
              attempts: 1,
            },
          ],
          error: null,
        };
      }
      if (fn === "complete_kyc_deletion_job") {
        completions.push({
          id: String(args?.p_job_id),
          success: Boolean(args?.p_success),
          error: (args?.p_error as string | null) ?? null,
        });
        return { data: { success: true }, error: null };
      }
      return { data: null, error: null };
    },
    storage: {
      from: () => ({
        remove: async () =>
          shouldFailStorage
            ? { data: null, error: { message: "Storage 503 timeout" } }
            : { data: [{ name: "aadhaar.jpg" }], error: null },
      }),
    },
  };

  const failRun = await processKycDeletionQueue(client, 10);
  assert.equal(failRun.status, 500);
  assert.equal(failRun.body.failedCount, 1);
  assert.deepEqual(completions[0], {
    id: "job-1",
    success: false,
    error: "Storage 503 timeout",
  });

  shouldFailStorage = false;
  const okRun = await processKycDeletionQueue(client, 10);
  assert.equal(okRun.status, 200);
  assert.equal(okRun.body.deletedCount, 1);
  assert.deepEqual(completions[1], {
    id: "job-1",
    success: true,
    error: null,
  });
});

// ── BUG-03 / BUG-04: Resumable Idempotent Account Deletion ───────────────────

test("BUG-03 / BUG-04: Account deletion blocks active delivery, preserves DB on Storage failure, and resumes cleanly after Auth retry", async () => {
  const userId = "00000000-0000-0000-0000-000000000010";
  let stage: "frozen" | "storage_cleaned" | "db_cleaned" | "completed" = "frozen";
  let activeDelivery = true;
  let storageFails = false;
  let authFails = true;
  let domainCleanupCalls = 0;

  const client = {
    rpc: async (fn: string, args?: Record<string, unknown>) => {
      if (fn === "begin_user_account_deletion") {
        if (activeDelivery) {
          return {
            data: { success: false, code: "ACTIVE_DELIVERY", error: "Active picked-up delivery in progress." },
            error: null,
          };
        }
        return {
          data: {
            success: true,
            stage,
            identity_paths: [`verification/${userId}/aadhaar.jpg`],
            listing_urls: [`https://example.supabase.co/storage/v1/object/public/food_images/${userId}/photo.jpg`],
          },
          error: null,
        };
      }
      if (fn === "mark_account_deletion_stage") {
        stage = String(args?.p_stage) as typeof stage;
        return { data: { success: true }, error: null };
      }
      if (fn === "cleanup_user_domain_data_for_deletion") {
        domainCleanupCalls++;
        stage = "db_cleaned";
        return { data: { success: true, stage: "db_cleaned" }, error: null };
      }
      return { data: null, error: null };
    },
    storage: {
      from: () => ({
        remove: async () =>
          storageFails
            ? { data: null, error: { message: "Bucket error" } }
            : { data: [], error: null },
      }),
    },
    auth: {
      admin: {
        deleteUser: async () =>
          authFails ? { error: { message: "Auth API 502" } } : { error: null },
      },
    },
  };

  // 1. Blocked during active picked-up delivery
  const blocked = await executeResumableAccountDeletion(client, userId);
  assert.equal(blocked.status, 409);
  assert.equal(domainCleanupCalls, 0);

  // 2. Storage fails -> abort BEFORE deleting DB domain rows
  activeDelivery = false;
  storageFails = true;
  const storageErr = await executeResumableAccountDeletion(client, userId);
  assert.equal(storageErr.status, 503);
  assert.equal(domainCleanupCalls, 0);

  // 3. Storage succeeds, Auth fails -> stops at db_cleaned
  storageFails = false;
  const authErr = await executeResumableAccountDeletion(client, userId);
  assert.equal(authErr.status, 503);
  assert.equal(domainCleanupCalls, 1);
  assert.equal(stage, "db_cleaned");

  // 4. Retry resumes at db_cleaned WITHOUT re-running DB deletion, finishes Auth removal
  authFails = false;
  const resumedOk = await executeResumableAccountDeletion(client, userId);
  assert.equal(resumedOk.status, 200);
  assert.equal(resumedOk.body.success, true);
  assert.equal(domainCleanupCalls, 1);
  assert.equal(stage, "completed");
});

// ── BUG-08: Audited Admin Signed URLs ────────────────────────────────────────

test("BUG-08: Signed KYC URL issuance enforces users.verify and fails closed if audit logging fails", async () => {
  const actorId = "00000000-0000-0000-0000-000000000003";
  const targetId = "00000000-0000-0000-0000-000000000009";
  let permitted = false;
  let auditFails = true;
  let signedCalls = 0;

  const deps = {
    userClient: {
      rpc: async () => ({ data: permitted, error: null }),
    },
    supabaseAdmin: {
      from: (table: string) => ({
        select: () => ({
          eq: () => ({
            maybeSingle: async () => ({
              data: {
                id: targetId,
                documents: {
                  aadhaar: `verification/${targetId}/aadhaar.jpg`,
                  selfie: `verification/${targetId}/selfie.jpg`,
                },
              },
              error: null,
            }),
          }),
        }),
        insert: async () => {
          if (table === "kyc_audit_logs" && auditFails) {
            return { error: { message: "audit log table unavailable" } };
          }
          return { error: null };
        },
      }),
      storage: {
        from: () => ({
          createSignedUrl: async (docPath: string) => {
            signedCalls++;
            return { data: { signedUrl: `https://signed.example/${docPath}` }, error: null };
          },
        }),
      },
    },
  };

  // Non-admin blocked
  const forbidden = await issueAuditedKycSignedUrls(deps, actorId, targetId);
  assert.equal(forbidden.status, 403);
  assert.equal(signedCalls, 0);

  // Admin blocked when audit insert fails
  permitted = true;
  const auditBlocked = await issueAuditedKycSignedUrls(deps, actorId, targetId);
  assert.equal(auditBlocked.status, 503);
  assert.equal(signedCalls, 0);

  // Admin succeeds after audit write succeeds
  auditFails = false;
  const ok = await issueAuditedKycSignedUrls(deps, actorId, targetId);
  assert.equal(ok.status, 200);
  assert.equal(signedCalls, 2);
  assert.match(String((ok.body.signedUrls as Record<string, string>).aadhaar), /aadhaar\.jpg/);
});

// ── BUG-11: Disposal Stage Validation ────────────────────────────────────────

test("BUG-11: handleReportUnsafeHandoff validates disposalStage and forwards to RPC", async () => {
  let capturedArgs: Record<string, unknown> | undefined;
  const mockClient = {
    rpc: async (_fn: string, args?: Record<string, unknown>) => {
      capturedArgs = args;
      return { data: { success: true, disposal_stage: args?.p_disposal_stage }, error: null };
    },
  };

  const badStage = await handleReportUnsafeHandoff({
    client: mockClient,
    taskId: "11111111-1111-4111-8111-111111111111",
    volunteerId: "vol-1",
    reason: "food_expired_in_transit",
    disposalConfirmed: true,
    disposalStage: "invalid_stage",
  });
  assert.equal(badStage.status, 400);

  const ok = await handleReportUnsafeHandoff({
    client: mockClient,
    taskId: "11111111-1111-4111-8111-111111111111",
    volunteerId: "vol-1",
    reason: "food_expired_in_transit",
    disposalConfirmed: true,
    disposalStage: "quarantined",
  });
  assert.equal(ok.status, 200);
  assert.equal(capturedArgs?.p_disposal_stage, "quarantined");
});

// ── BUG-14 / AUD-03: Signed Food Classification Token ────────────────────────

test("AUD-03 / BUG-14: Food classification HMAC tokens resist tampering, user substitution, and expiry", () => {
  const secret = "test-classification-secret";
  const metrics = sanitizeClassificationMetrics("donor-1", {
    estimated_safe_hours: 4,
    spoilage_risk: "low",
    confidence_score: 95,
    priority_score: 70,
    detected_items: ["Dal", "Roti"],
    freshness_score: 92,
    quality_status: "excellent",
  });

  const token = signFoodClassificationToken(secret, metrics, 60_000);
  assert.equal(verifyFoodClassificationToken(secret, token, "donor-1").valid, true);
  assert.equal(verifyFoodClassificationToken(secret, token, "attacker-2").valid, false);

  const [payloadPart, sigPart] = token.split(".");
  const tamperedPayload = Buffer.from(
    JSON.stringify({ ...metrics, freshness_score: 100, exp: Date.now() + 60_000 }),
    "utf8"
  ).toString("base64url");
  assert.equal(verifyFoodClassificationToken(secret, `${tamperedPayload}.${sigPart}`, "donor-1").valid, false);
  assert.equal(verifyFoodClassificationToken(secret, `${payloadPart}.bad`, "donor-1").valid, false);

  const expiredToken = signFoodClassificationToken(secret, metrics, -1000);
  assert.equal(verifyFoodClassificationToken(secret, expiredToken, "donor-1").valid, false);
});

// ── Checklist #17: Notification Dispatcher Respects Preferences ──────────────

test("Checklist #17: Notification dispatcher honors email opt-out and skips unconfigured sends cleanly", async () => {
  const updates: Array<{ id: string; status: string }> = [];
  const sentEmails: Array<{ to: string; subject: string }> = [];

  const mockRows = [
    { id: "del-optout", notification_id: "n-1", user_id: "u-optout", channel: "email", preference_enabled: true },
    { id: "del-send", notification_id: "n-2", user_id: "u-send", channel: "email", preference_enabled: true },
  ];

  const client = {
    from: (table: string) => {
      if (table === "notification_deliveries") {
        return {
          select: () => ({
            eq: () => ({
              eq: () => ({
                order: () => ({
                  limit: async () => ({ data: mockRows, error: null }),
                }),
              }),
            }),
          }),
          update: (patch: { status: string }) => ({
            eq: async (_col: string, id: string) => {
              updates.push({ id, status: patch.status });
              return { error: null };
            },
          }),
        };
      }
      if (table === "profiles") {
        return {
          select: () => ({
            eq: (_col: string, id: string) => ({
              maybeSingle: async () => ({
                data: { notification_preferences: { email: id === "u-send", push: true } },
                error: null,
              }),
            }),
          }),
        };
      }
      if (table === "notifications") {
        return {
          select: () => ({
            eq: () => ({
              maybeSingle: async () => ({
                data: { title: "Urgent Safety Alert", message: "Inspect report" },
                error: null,
              }),
            }),
          }),
        };
      }
      return {};
    },
    auth: {
      admin: {
        getUserById: async (id: string) => ({
          data: { user: { email: `${id}@example.com` } },
          error: null,
        }),
      },
    },
  };

  const result = await dispatchPendingNotificationDeliveries(client, {
    limit: 10,
    transport: {
      sendEmail: async ({ to, subject }) => {
        sentEmails.push({ to, subject });
        return { ok: true };
      },
    },
  });

  assert.equal(result.skippedByPreference, 1);
  assert.equal(result.sent, 1);
  assert.deepEqual(sentEmails, [{ to: "u-send@example.com", subject: "Urgent Safety Alert" }]);
  assert.deepEqual(updates, [
    { id: "del-optout", status: "skipped_by_preference" },
    { id: "del-send", status: "sent" },
  ]);
});

// ── BUG-13 & #15: Canonical Lock Acquisition Order & Non-Silent pg_cron ──────

test("BUG-13 / #15: Lifecycle RPCs acquire FOR UPDATE locks monotonically and pg_cron fails closed", () => {
  const m4 = fs.readFileSync(
    path.join(process.cwd(), "supabase/migrations/20261205040000_second_security_audit_remediation.sql"),
    "utf8"
  );

  // Canonical hierarchy: profiles (0) < food_listings (1) < food_requests (2) < volunteer_tasks (3)
  const lockRank: Record<string, number> = {
    profiles: 0,
    food_listings: 1,
    food_requests: 2,
    volunteer_tasks: 3,
  };

  const fnsToAudit = [
    "reserve_listing_on_request",
    "claim_volunteer_task",
    "handle_task_assignment",
    "generate_qr_token",
    "verify_qr_token",
    "abort_volunteer_task",
    "cancel_food_request",
    "cleanup_stale_requests",
    "reconcile_expired_food_lifecycle",
    "auto_expire_stale_tasks",
  ];

  for (const fn of fnsToAudit) {
    const fnMatch = m4.match(new RegExp(`CREATE OR REPLACE FUNCTION public\\.${fn}\\([\\s\\S]*?\\r?\\n\\$\\$;`));
    assert.ok(fnMatch, `Expected SQL function public.${fn} in remediation migration`);
    const body = fnMatch[0];

    // Inspect explicit single-table FOR UPDATE statements ("FROM public.<table> ... FOR UPDATE")
    const locks: Array<{ table: string; index: number }> = [];
    for (const table of Object.keys(lockRank)) {
      const stmtRe = new RegExp(
        `(?:PERFORM\\s+1|SELECT\\s+[\\s\\S]{1,120}?)\\s+FROM\\s+public\\.${table}\\b[\\s\\S]{0,160}?FOR\\s+UPDATE`,
        "gi"
      );
      let hit: RegExpExecArray | null;
      while ((hit = stmtRe.exec(body)) !== null) {
        locks.push({ table, index: hit.index });
      }
    }
    locks.sort((a, b) => a.index - b.index);

    let maxRank = -1;
    for (const lock of locks) {
      const rank = lockRank[lock.table];
      assert.ok(
        rank >= maxRank,
        `${fn} violated canonical lock order (saw ${lock.table} rank ${rank} after rank ${maxRank})`
      );
      maxRank = rank;
    }
  }

  // Checklist #15: strict scheduled wrappers raise on failure and migration only softens missing pg_cron when test flag is explicitly enabled
  assert.match(m4, /RAISE EXCEPTION 'Scheduled stale task cleanup failed: %'/);
  assert.match(m4, /RAISE EXCEPTION 'Scheduled KYC retention purge failed: %'/);
  assert.match(m4, /current_setting\('app\.allow_missing_pg_cron', true\) = 'true'/);
  assert.match(m4, /RAISE EXCEPTION 'pg_cron extension is required in production/);
});
