export interface KycDeletionJobRow {
  id: string;
  user_id: string | null;
  bucket_id: string;
  object_path: string;
  doc_key: string | null;
  reason: string;
  attempts: number;
}

export interface StorageRemoveResult {
  data: unknown;
  error: { message?: string } | null;
}

export interface KycWorkerClient {
  rpc: (
    fn: string,
    args?: Record<string, unknown>
  ) => PromiseLike<{ data: unknown; error: { message?: string } | null }>;
  storage: {
    from: (bucket: string) => {
      remove: (paths: string[]) => Promise<StorageRemoveResult>;
    };
  };
}

/**
 * Deletes an array of Storage objects and fails explicitly if the Storage API
 * returns an error so callers never erase DB metadata while files remain.
 */
export async function removeStoragePathsConfirmed(
  client: KycWorkerClient,
  bucket: string,
  paths: string[]
): Promise<{ ok: true; removedCount: number } | { ok: false; error: string }> {
  const uniquePaths = Array.from(new Set(paths.filter((p) => typeof p === "string" && p.length > 0)));
  if (uniquePaths.length === 0) {
    return { ok: true, removedCount: 0 };
  }

  try {
    const { error } = await client.storage.from(bucket).remove(uniquePaths);
    if (error) {
      return { ok: false, error: error.message || `Failed to delete files from ${bucket}` };
    }
    return { ok: true, removedCount: uniquePaths.length };
  } catch (err: unknown) {
    return {
      ok: false,
      error: err instanceof Error ? err.message : `Unexpected error deleting from ${bucket}`,
    };
  }
}

/**
 * Enqueues any expired KYC profiles into `kyc_deletion_queue`, claims due jobs,
 * deletes the real files from Supabase Storage via Storage API, and only clears
 * `profiles.documents` / records the completion audit log AFTER confirmed removal.
 */
export async function processKycDeletionQueue(
  client: KycWorkerClient,
  batchSize = 25
): Promise<{ status: number; body: Record<string, unknown> }> {
  try {
    const { data: enqueueData, error: enqueueErr } = await client.rpc("purge_expired_kyc_artifacts");
    const enqueuePayload =
      enqueueData && typeof enqueueData === "object"
        ? (enqueueData as Record<string, unknown>)
        : null;

    if (enqueueErr || enqueuePayload?.success !== true) {
      console.error("[kyc-retention] purge_expired_kyc_artifacts failed:", enqueueErr || enqueueData);
      return {
        status: 500,
        body: { success: false, error: "Failed to enqueue expired KYC artifacts." },
      };
    }

    const { data: claimedData, error: claimErr } = await client.rpc("claim_kyc_deletion_jobs", {
      p_batch_size: batchSize,
    });

    if (claimErr) {
      console.error("[kyc-retention] claim_kyc_deletion_jobs failed:", claimErr);
      return {
        status: 500,
        body: { success: false, error: "Failed to claim KYC deletion jobs." },
      };
    }

    const jobs = Array.isArray(claimedData) ? (claimedData as KycDeletionJobRow[]) : [];
    let deletedCount = 0;
    let failedCount = 0;

    for (const job of jobs) {
      const rmResult = await removeStoragePathsConfirmed(client, job.bucket_id || "identity_docs", [
        job.object_path,
      ]);

      if (rmResult.ok) {
        const { error: doneErr } = await client.rpc("complete_kyc_deletion_job", {
          p_job_id: job.id,
          p_success: true,
          p_error: null,
        });
        if (doneErr) {
          console.error(`[kyc-retention] complete_kyc_deletion_job(${job.id}) error:`, doneErr);
          failedCount++;
        } else {
          deletedCount++;
        }
      } else {
        failedCount++;
        await client.rpc("complete_kyc_deletion_job", {
          p_job_id: job.id,
          p_success: false,
          p_error: rmResult.error,
        });
      }
    }

    return {
      status: failedCount > 0 && deletedCount === 0 ? 500 : 200,
      body: {
        success: failedCount === 0,
        partialFailure: failedCount > 0 && deletedCount > 0,
        enqueued: enqueuePayload.enqueued_storage_deletions ?? 0,
        clearedMetadataOnly: enqueuePayload.cleared_metadata_only ?? 0,
        claimed: jobs.length,
        deletedCount,
        failedCount,
      },
    };
  } catch (err: unknown) {
    console.error("[kyc-retention] worker exception:", err);
    return {
      status: 500,
      body: { success: false, error: "KYC retention worker failed." },
    };
  }
}
