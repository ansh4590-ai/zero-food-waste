import { removeStoragePathsConfirmed, type KycWorkerClient } from "./kycRetentionWorker.js";

export interface AccountDeletionClient extends KycWorkerClient {
  auth: {
    admin: {
      deleteUser: (userId: string) => Promise<{ error: { message?: string } | null }>;
    };
  };
}

export function extractListingImagePaths(listingUrls: unknown[], userId: string): string[] {
  const marker = "/storage/v1/object/public/food_images/";
  return listingUrls
    .map((url) => {
      if (typeof url !== "string") return null;
      const idx = url.indexOf(marker);
      return idx >= 0 ? url.slice(idx + marker.length) : null;
    })
    .filter((p): p is string => Boolean(p && p.startsWith(`${userId}/`) && !p.includes("..")));
}

/**
 * Idempotent, resumable 4-stage account deletion workflow (BUG-03, BUG-04):
 *  1. begin_user_account_deletion: checks active picked_up across ALL 3 roles
 *     (donor, receiver, volunteer) & freezes new concurrent activity.
 *  2. Storage API removal of identity_docs + food_images (DB rows stay intact
 *     until Storage deletion confirms!).
 *  3. cleanup_user_domain_data_for_deletion: releases open tasks safely and
 *     removes DB FKs while preserving pseudonymized KYC audit trail.
 *  4. auth.admin.deleteUser: deletes Auth record; retriable if transient error.
 */
export async function executeResumableAccountDeletion(
  client: AccountDeletionClient,
  userId: string
): Promise<{ status: number; body: Record<string, unknown> }> {
  const { data: prep, error: prepErr } = await client.rpc("begin_user_account_deletion", {
    p_user_id: userId,
  });

  if (prepErr) {
    console.error("[account DELETE] begin_user_account_deletion failed:", prepErr);
    return { status: 500, body: { error: "Could not start account deletion." } };
  }

  const prepData = prep as {
    success?: boolean;
    code?: string;
    error?: string;
    stage?: string;
    identity_paths?: string[];
    listing_urls?: unknown[];
  } | null;

  if (prepData?.success !== true) {
    const status = prepData?.code === "ACTIVE_DELIVERY" ? 409 : prepData?.code === "NOT_FOUND" ? 404 : 400;
    return {
      status,
      body: { error: prepData?.error || "Account cannot be deleted right now." },
    };
  }

  let stage = prepData.stage || "frozen";

  if (stage === "frozen") {
    const idPaths = (prepData.identity_paths ?? []).filter(
      (p): p is string => typeof p === "string" && p.startsWith(`verification/${userId}/`) && !p.includes("..")
    );
    const foodPaths = extractListingImagePaths(prepData.listing_urls ?? [], userId);

    const idRemove = await removeStoragePathsConfirmed(client, "identity_docs", idPaths);
    if (idRemove.ok === false) {
      await client.rpc("mark_account_deletion_stage", {
        p_user_id: userId,
        p_stage: "frozen",
        p_error: idRemove.error,
      });
      return {
        status: 503,
        body: {
          error: "Could not delete identity documents from storage. Please retry to resume safely.",
        },
      };
    }

    const foodRemove = await removeStoragePathsConfirmed(client, "food_images", foodPaths);
    if (foodRemove.ok === false) {
      await client.rpc("mark_account_deletion_stage", {
        p_user_id: userId,
        p_stage: "frozen",
        p_error: foodRemove.error,
      });
      return {
        status: 503,
        body: {
          error: "Could not remove listing photos from storage. Please retry to resume safely.",
        },
      };
    }

    await client.rpc("mark_account_deletion_stage", {
      p_user_id: userId,
      p_stage: "storage_cleaned",
      p_error: null,
    });
    stage = "storage_cleaned";
  }

  if (stage === "storage_cleaned") {
    const { data: cleanupData, error: cleanupErr } = await client.rpc(
      "cleanup_user_domain_data_for_deletion",
      { p_user_id: userId }
    );

    const cleanupRes = cleanupData as { success?: boolean; code?: string; error?: string } | null;
    if (cleanupErr || cleanupRes?.success !== true) {
      const status = cleanupRes?.code === "ACTIVE_DELIVERY" ? 409 : 500;
      return {
        status,
        body: {
          error: cleanupRes?.error || "Failed to clean up account domain records. Please retry.",
        },
      };
    }
    stage = "db_cleaned";
  }

  if (stage === "db_cleaned") {
    const { error: authDeleteErr } = await client.auth.admin.deleteUser(userId);
    if (authDeleteErr) {
      console.error("[account DELETE] auth.admin.deleteUser failed:", authDeleteErr);
      await client.rpc("mark_account_deletion_stage", {
        p_user_id: userId,
        p_stage: "db_cleaned",
        p_error: authDeleteErr.message || "Auth deleteUser failed",
      });
      return {
        status: 503,
        body: {
          error: "Domain data removed, but authentication deletion failed temporarily. Retry to finish.",
        },
      };
    }

    await client.rpc("mark_account_deletion_stage", {
      p_user_id: userId,
      p_stage: "completed",
      p_error: null,
    });
  }

  return { status: 200, body: { success: true } };
}
