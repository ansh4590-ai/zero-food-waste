-- =============================================================================
-- Migration: 20261205040000_second_security_audit_remediation.sql
-- Description (Second Security Audit Remediation: BUG-01 .. BUG-14, #15..#17):
--   - BUG-01: Safe idempotent Aadhaar redaction (TEXT/TEXT CASE match).
--   - BUG-02 / BUG-10: Durable KYC Storage deletion queue + retention backfill
--     + pending KYC expiration/purge confirmed before clearing profile refs.
--   - BUG-03 / BUG-04: Concurrency-safe, resumable 4-stage account deletion
--     blocking all 3 delivery roles (donor, receiver, volunteer) during
--     picked_up tasks and freezing new concurrent obligations.
--   - BUG-05: Prevents reactivating expired/past-window/unsafe listings across
--     cancellation, abort, cleanup, and account deletion.
--   - BUG-06: Preserves privacy-safe KYC audit logs (nullable ON DELETE SET NULL
--     with SHA-256 pseudonymized reference hashes + 365d retention window).
--   - BUG-07 / BUG-08 / BUG-09: Removes direct client DELETE & admin SELECT on
--     identity_docs (enforcing audited signed-URL backend + withdrawal RPC),
--     and resets verification flags & stale AI scores when returning to pending
--     or replacing documents.
--   - BUG-11 / BUG-12: Changes report_unsafe_food_handoff p_disposal_confirmed
--     default to FALSE, adds disposal_stage tracking, enhances generate_qr_token
--     error codes, and reconciles expired assigned tasks automatically.
--   - BUG-13: Standardizes canonical SQL lock acquisition order:
--     profiles -> food_listings -> food_requests -> volunteer_tasks.
--   - BUG-14 / AUD-03: Revokes all sensitive table/column INSERT & UPDATE
--     privileges on food_listings, guards safety & expiry columns with
--     protect_food_listing_safety_fields() trigger.
--   - #15: Ensures non-silent pg_cron validation/replacement & failure alarms.
--   - #16: Adds dedicated support.manage permission & support_tickets bounds.
--   - #17: Enforces valid_notification_preferences CHECK constraint & delivery
--     outbox trigger respecting email/push opt-outs.
-- =============================================================================

BEGIN;

-- ─── 1. BUG-01 Idempotent Guard: Redact any leftover plaintext Aadhaar ───────
UPDATE public.profiles
SET extracted_data = jsonb_strip_nulls(
  jsonb_build_object(
    'name', extracted_data->'name',
    'id_last4', CASE
      WHEN (extracted_data->>'aadhaar') ~ '\d{4}[\s-]?\d{4}[\s-]?\d{4}'
        THEN 'XXXX-XXXX-' || right(regexp_replace(extracted_data->>'aadhaar', '\D', '', 'g'), 4)
      ELSE extracted_data->>'id_last4'
    END,
    'has_id_number', COALESCE(
      CASE WHEN jsonb_typeof(extracted_data->'has_id_number') = 'boolean' THEN (extracted_data->>'has_id_number')::boolean ELSE NULL END,
      COALESCE(extracted_data->>'aadhaar', extracted_data->>'id_last4') IS NOT NULL
    )
  )
)
WHERE extracted_data IS NOT NULL
  AND extracted_data ? 'aadhaar';

-- ─── 2. BUG-06: Privacy-Safe KYC Audit Log Survival Across Account Deletion ──
CREATE OR REPLACE FUNCTION public.audit_user_ref_hash(p_user_id UUID)
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
STRICT
SET search_path = pg_catalog
AS $$
  SELECT encode(sha256(('zfw-kyc-audit-v1:' || p_user_id::text)::bytea), 'hex');
$$;

REVOKE ALL ON FUNCTION public.audit_user_ref_hash(UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.audit_user_ref_hash(UUID) TO service_role;

ALTER TABLE public.kyc_audit_logs
  ALTER COLUMN actor_id DROP NOT NULL,
  ALTER COLUMN target_user_id DROP NOT NULL,
  ADD COLUMN IF NOT EXISTS actor_ref_hash TEXT,
  ADD COLUMN IF NOT EXISTS target_ref_hash TEXT,
  ADD COLUMN IF NOT EXISTS retain_until TIMESTAMPTZ NOT NULL DEFAULT (NOW() + INTERVAL '365 days');

ALTER TABLE public.kyc_audit_logs
  DROP CONSTRAINT IF EXISTS kyc_audit_logs_actor_id_fkey,
  DROP CONSTRAINT IF EXISTS kyc_audit_logs_target_user_id_fkey,
  DROP CONSTRAINT IF EXISTS kyc_audit_logs_action_check;

ALTER TABLE public.kyc_audit_logs
  ADD CONSTRAINT kyc_audit_logs_actor_id_fkey
    FOREIGN KEY (actor_id) REFERENCES auth.users(id) ON DELETE SET NULL,
  ADD CONSTRAINT kyc_audit_logs_target_user_id_fkey
    FOREIGN KEY (target_user_id) REFERENCES auth.users(id) ON DELETE SET NULL,
  ADD CONSTRAINT kyc_audit_logs_action_check
    CHECK (action IN (
      'view_documents',
      'approve_kyc',
      'reject_kyc',
      'reset_pending',
      'retention_purge_enqueued',
      'retention_purge',
      'user_delete_docs',
      'user_withdraw_pending',
      'account_erasure'
    ));

UPDATE public.kyc_audit_logs
SET
  actor_ref_hash  = COALESCE(actor_ref_hash, CASE WHEN actor_id IS NOT NULL THEN public.audit_user_ref_hash(actor_id) ELSE NULL END),
  target_ref_hash = COALESCE(target_ref_hash, CASE WHEN target_user_id IS NOT NULL THEN public.audit_user_ref_hash(target_user_id) ELSE NULL END)
WHERE (actor_id IS NOT NULL AND actor_ref_hash IS NULL)
   OR (target_user_id IS NOT NULL AND target_ref_hash IS NULL);

CREATE OR REPLACE FUNCTION public.populate_kyc_audit_hashes()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
BEGIN
  IF NEW.actor_id IS NOT NULL AND NEW.actor_ref_hash IS NULL THEN
    NEW.actor_ref_hash := public.audit_user_ref_hash(NEW.actor_id);
  END IF;
  IF NEW.target_user_id IS NOT NULL AND NEW.target_ref_hash IS NULL THEN
    NEW.target_ref_hash := public.audit_user_ref_hash(NEW.target_user_id);
  END IF;
  IF NEW.retain_until IS NULL THEN
    NEW.retain_until := NOW() + INTERVAL '365 days';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trigger_populate_kyc_audit_hashes ON public.kyc_audit_logs;
CREATE TRIGGER trigger_populate_kyc_audit_hashes
  BEFORE INSERT ON public.kyc_audit_logs
  FOR EACH ROW
  EXECUTE FUNCTION public.populate_kyc_audit_hashes();

CREATE INDEX IF NOT EXISTS idx_kyc_audit_logs_retain_until ON public.kyc_audit_logs (retain_until);

-- ─── 3. BUG-02 / BUG-10: Durable KYC Storage Deletion Queue & Backfill ───────
CREATE TABLE IF NOT EXISTS public.kyc_deletion_queue (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID REFERENCES auth.users(id) ON DELETE SET NULL,
  user_ref_hash TEXT,
  bucket_id TEXT NOT NULL DEFAULT 'identity_docs',
  object_path TEXT NOT NULL,
  doc_key TEXT,
  reason TEXT NOT NULL DEFAULT 'retention_purge',
  status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'processing', 'completed', 'failed')),
  attempts INT NOT NULL DEFAULT 0,
  last_error TEXT,
  next_retry_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  processed_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_kyc_deletion_queue_active_object
  ON public.kyc_deletion_queue (bucket_id, object_path)
  WHERE status IN ('pending', 'processing', 'failed');

CREATE INDEX IF NOT EXISTS idx_kyc_deletion_queue_due
  ON public.kyc_deletion_queue (status, next_retry_at);

ALTER TABLE public.kyc_deletion_queue ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.kyc_deletion_queue FROM PUBLIC, anon, authenticated;
GRANT ALL PRIVILEGES ON TABLE public.kyc_deletion_queue TO service_role;

-- Backfill missing retention deadlines for approved, rejected, pending, and stale unset docs (BUG-10)
UPDATE public.profiles
SET documents_retain_until = CASE
  WHEN verification_status = 'approved'
    THEN COALESCE(kyc_reviewed_at, updated_at, NOW()) + INTERVAL '24 hours'
  WHEN verification_status = 'rejected'
    THEN COALESCE(kyc_reviewed_at, updated_at, NOW()) + INTERVAL '7 days'
  WHEN verification_status = 'pending'
    THEN COALESCE(kyc_submitted_at, updated_at, NOW()) + INTERVAL '30 days'
  ELSE NOW()
END
WHERE documents_retain_until IS NULL
  AND (
    COALESCE(documents, '{}'::jsonb) <> '{}'::jsonb
    OR COALESCE(extracted_data, '{}'::jsonb) <> '{}'::jsonb
  );

-- Enqueue expired KYC objects into durable deletion queue WITHOUT erasing profile refs early
CREATE OR REPLACE FUNCTION public.purge_expired_kyc_artifacts()
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_row RECORD;
  v_key TEXT;
  v_val JSONB;
  v_path TEXT;
  v_enqueued INT := 0;
  v_cleared_meta_only INT := 0;
  v_audit_pruned INT := 0;
  v_has_paths BOOLEAN;
  v_is_abandoned_pending BOOLEAN;
BEGIN
  FOR v_row IN
    SELECT id, verification_status, documents, extracted_data
    FROM public.profiles
    WHERE documents_retain_until IS NOT NULL
      AND documents_retain_until <= NOW()
      AND (
        COALESCE(documents, '{}'::jsonb) <> '{}'::jsonb
        OR COALESCE(extracted_data, '{}'::jsonb) <> '{}'::jsonb
        OR verification_status = 'pending'
      )
    ORDER BY id
    FOR UPDATE
  LOOP
    v_has_paths := FALSE;
    v_is_abandoned_pending := (v_row.verification_status = 'pending');

    IF v_row.documents IS NOT NULL AND jsonb_typeof(v_row.documents) = 'object' THEN
      FOR v_key, v_val IN SELECT key, value FROM jsonb_each(v_row.documents) LOOP
        IF jsonb_typeof(v_val) = 'string' THEN
          v_path := v_val #>> '{}';
          IF v_path LIKE ('verification/' || v_row.id::text || '/%') THEN
            v_has_paths := TRUE;
            INSERT INTO public.kyc_deletion_queue (
              user_id, user_ref_hash, bucket_id, object_path, doc_key, reason, status, next_retry_at
            )
            VALUES (
              v_row.id,
              public.audit_user_ref_hash(v_row.id),
              'identity_docs',
              v_path,
              v_key,
              CASE WHEN v_is_abandoned_pending THEN 'abandoned_pending_purge' ELSE 'retention_purge' END,
              'pending',
              NOW()
            )
            ON CONFLICT (bucket_id, object_path) WHERE status IN ('pending', 'processing', 'failed')
            DO NOTHING;

            IF FOUND THEN
              v_enqueued := v_enqueued + 1;
            END IF;
          END IF;
        END IF;
      END LOOP;
    END IF;

    IF v_has_paths THEN
      -- Preserve profiles.documents until Storage API removal completes; audit queue insertion
      INSERT INTO public.kyc_audit_logs (target_user_id, target_ref_hash, action, reason)
      VALUES (
        v_row.id,
        public.audit_user_ref_hash(v_row.id),
        'retention_purge_enqueued',
        CASE WHEN v_is_abandoned_pending THEN 'Abandoned pending KYC documents queued for Storage deletion'
             ELSE 'Post-review KYC documents queued for Storage deletion' END
      );
    ELSE
      -- No Storage objects left; clear extracted metadata and abandon stale pending state cleanly
      UPDATE public.profiles
      SET documents              = '{}'::jsonb,
          extracted_data         = '{}'::jsonb,
          documents_retain_until = NULL,
          verification_status    = CASE WHEN v_is_abandoned_pending THEN 'unset' ELSE verification_status END,
          kyc_score              = CASE WHEN v_is_abandoned_pending THEN 0 ELSE kyc_score END,
          face_match_score       = CASE WHEN v_is_abandoned_pending THEN NULL ELSE face_match_score END,
          kyc_auto_status        = CASE WHEN v_is_abandoned_pending THEN 'pending' ELSE kyc_auto_status END,
          updated_at             = NOW()
      WHERE id = v_row.id;

      INSERT INTO public.kyc_audit_logs (target_user_id, target_ref_hash, action, reason, metadata)
      VALUES (
        v_row.id,
        public.audit_user_ref_hash(v_row.id),
        'retention_purge',
        'Automatic KYC retention metadata purge (no Storage files remaining)',
        jsonb_build_object('outcome', 'metadata_cleared')
      );

      v_cleared_meta_only := v_cleared_meta_only + 1;
    END IF;
  END LOOP;

  -- Enforce audit log retention expiry (365d)
  DELETE FROM public.kyc_audit_logs WHERE retain_until <= NOW();
  GET DIAGNOSTICS v_audit_pruned = ROW_COUNT;

  RETURN json_build_object(
    'success', true,
    'enqueued_storage_deletions', v_enqueued,
    'cleared_metadata_only', v_cleared_meta_only,
    'audit_logs_pruned', v_audit_pruned
  );
EXCEPTION WHEN OTHERS THEN
  RETURN json_build_object('success', false, 'error', SQLERRM);
END;
$$;

REVOKE ALL ON FUNCTION public.purge_expired_kyc_artifacts() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.purge_expired_kyc_artifacts() TO service_role;

CREATE OR REPLACE FUNCTION public.claim_kyc_deletion_jobs(p_batch_size INT DEFAULT 25)
RETURNS SETOF public.kyc_deletion_queue
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
BEGIN
  RETURN QUERY
  WITH due AS (
    SELECT q.id
    FROM public.kyc_deletion_queue q
    WHERE q.status IN ('pending', 'failed')
      AND q.attempts < 10
      AND q.next_retry_at <= NOW()
    ORDER BY q.created_at ASC
    LIMIT GREATEST(1, LEAST(COALESCE(p_batch_size, 25), 100))
    FOR UPDATE SKIP LOCKED
  )
  UPDATE public.kyc_deletion_queue q
  SET status = 'processing',
      attempts = q.attempts + 1
  FROM due
  WHERE q.id = due.id
  RETURNING q.*;
END;
$$;

REVOKE ALL ON FUNCTION public.claim_kyc_deletion_jobs(INT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_kyc_deletion_jobs(INT) TO service_role;

CREATE OR REPLACE FUNCTION public.complete_kyc_deletion_job(
  p_job_id UUID,
  p_success BOOLEAN,
  p_error TEXT DEFAULT NULL
)
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_job public.kyc_deletion_queue%ROWTYPE;
  v_profile RECORD;
  v_new_docs JSONB;
  v_has_other_pending BOOLEAN;
BEGIN
  SELECT * INTO v_job
  FROM public.kyc_deletion_queue
  WHERE id = p_job_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'Deletion job not found.');
  END IF;

  IF NOT p_success THEN
    UPDATE public.kyc_deletion_queue
    SET status = 'failed',
        last_error = left(COALESCE(p_error, 'Storage deletion failed'), 500),
        next_retry_at = NOW() + make_interval(mins => LEAST(60, POWER(2, LEAST(attempts, 6))::INT))
    WHERE id = p_job_id;

    INSERT INTO public.kyc_audit_logs (target_user_id, target_ref_hash, action, reason, metadata)
    VALUES (
      v_job.user_id,
      v_job.user_ref_hash,
      'retention_purge',
      'Storage object deletion attempt failed; scheduled retry',
      jsonb_build_object(
        'outcome', 'storage_delete_failed',
        'object_path', v_job.object_path,
        'attempts', v_job.attempts,
        'error', left(COALESCE(p_error, 'unknown'), 200)
      )
    );

    RETURN json_build_object('success', true, 'job_status', 'failed');
  END IF;

  UPDATE public.kyc_deletion_queue
  SET status = 'completed',
      last_error = NULL,
      processed_at = NOW()
  WHERE id = p_job_id;

  IF v_job.user_id IS NOT NULL THEN
    SELECT id, verification_status, documents
    INTO v_profile
    FROM public.profiles
    WHERE id = v_job.user_id
    FOR UPDATE;

    IF FOUND THEN
      v_new_docs := COALESCE(v_profile.documents, '{}'::jsonb);
      IF v_job.doc_key IS NOT NULL AND (v_new_docs ->> v_job.doc_key) = v_job.object_path THEN
        v_new_docs := v_new_docs - v_job.doc_key;
      ELSE
        -- Remove any matching key pointing to this confirmed-deleted object path
        SELECT COALESCE(jsonb_object_agg(k, v), '{}'::jsonb)
        INTO v_new_docs
        FROM jsonb_each(v_new_docs) AS e(k, v)
        WHERE (jsonb_typeof(v) <> 'string' OR (v #>> '{}') <> v_job.object_path);
      END IF;

      SELECT EXISTS (
        SELECT 1 FROM public.kyc_deletion_queue
        WHERE user_id = v_job.user_id
          AND status IN ('pending', 'processing', 'failed')
      ) INTO v_has_other_pending;

      UPDATE public.profiles
      SET documents              = v_new_docs,
          extracted_data         = CASE WHEN v_new_docs = '{}'::jsonb AND NOT v_has_other_pending THEN '{}'::jsonb ELSE extracted_data END,
          documents_retain_until = CASE WHEN v_new_docs = '{}'::jsonb AND NOT v_has_other_pending THEN NULL ELSE documents_retain_until END,
          verification_status    = CASE
            WHEN v_job.reason = 'abandoned_pending_purge'
             AND v_profile.verification_status = 'pending'
             AND v_new_docs = '{}'::jsonb
             AND NOT v_has_other_pending
            THEN 'unset'
            ELSE verification_status
          END,
          kyc_score = CASE
            WHEN v_job.reason = 'abandoned_pending_purge'
             AND v_profile.verification_status = 'pending'
             AND v_new_docs = '{}'::jsonb
             AND NOT v_has_other_pending
            THEN 0 ELSE kyc_score
          END,
          face_match_score = CASE
            WHEN v_job.reason = 'abandoned_pending_purge'
             AND v_profile.verification_status = 'pending'
             AND v_new_docs = '{}'::jsonb
             AND NOT v_has_other_pending
            THEN NULL ELSE face_match_score
          END,
          updated_at = NOW()
      WHERE id = v_job.user_id;
    END IF;
  END IF;

  INSERT INTO public.kyc_audit_logs (target_user_id, target_ref_hash, action, reason, metadata)
  VALUES (
    v_job.user_id,
    v_job.user_ref_hash,
    'retention_purge',
    'Confirmed Storage object deletion and reference cleanup',
    jsonb_build_object(
      'outcome', 'storage_deleted',
      'bucket', v_job.bucket_id,
      'doc_key', v_job.doc_key
    )
  );

  RETURN json_build_object('success', true, 'job_status', 'completed');
EXCEPTION WHEN OTHERS THEN
  RETURN json_build_object('success', false, 'error', SQLERRM);
END;
$$;

REVOKE ALL ON FUNCTION public.complete_kyc_deletion_job(UUID, BOOLEAN, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.complete_kyc_deletion_job(UUID, BOOLEAN, TEXT) TO service_role;

-- ─── 4. BUG-07 / BUG-08 / BUG-09: Storage Policies, Audited Signing, KYC Reset
-- Remove direct admin storage SELECT & user storage DELETE on identity_docs
DROP POLICY IF EXISTS "Admins can view all docs" ON storage.objects;
DROP POLICY IF EXISTS "Users can delete their own docs" ON storage.objects;

DROP POLICY IF EXISTS "Users can upload their own docs" ON storage.objects;
CREATE POLICY "Users can upload their own docs" ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'identity_docs'
    AND (storage.foldername(name))[1] = 'verification'
    AND (storage.foldername(name))[2] = auth.uid()::TEXT
  );

-- Fix admin_update_kyc_status pending reset (BUG-09) & hash-safe audit logs
CREATE OR REPLACE FUNCTION public.admin_update_kyc_status(
  p_user_id UUID,
  p_status TEXT,
  p_rejection_reason TEXT DEFAULT NULL
)
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_rows_affected INT;
  v_action TEXT;
BEGIN
  IF auth.uid() IS NULL OR NOT public.has_permission(auth.uid(), 'users.verify') THEN
    RETURN json_build_object('success', false, 'error', 'Unauthorized: admin access required.');
  END IF;

  IF p_status NOT IN ('approved', 'rejected', 'pending') THEN
    RETURN json_build_object('success', false, 'error', 'Invalid status. Use approved, rejected, or pending.');
  END IF;

  IF p_status = 'approved' THEN
    v_action := 'approve_kyc';
    UPDATE public.profiles
    SET verification_status           = 'approved',
        is_verified                   = true,
        document_verified             = true,
        verification_rejection_reason = NULL,
        kyc_reviewed_at               = NOW(),
        documents_retain_until        = NOW() + INTERVAL '24 hours',
        updated_at                    = NOW()
    WHERE id = p_user_id;
  ELSIF p_status = 'rejected' THEN
    v_action := 'reject_kyc';
    UPDATE public.profiles
    SET verification_status           = 'rejected',
        is_verified                   = false,
        document_verified             = false,
        verification_rejection_reason = p_rejection_reason,
        kyc_reviewed_at               = NOW(),
        documents_retain_until        = NOW() + INTERVAL '7 days',
        updated_at                    = NOW()
    WHERE id = p_user_id;
  ELSE
    v_action := 'reset_pending';
    UPDATE public.profiles
    SET verification_status           = 'pending',
        is_verified                   = false,
        document_verified             = false,
        verification_rejection_reason = NULL,
        kyc_score                     = 0,
        face_match_score              = NULL,
        kyc_auto_status               = 'pending',
        extracted_data                = '{}'::jsonb,
        kyc_reviewed_at               = NULL,
        documents_retain_until        = NOW() + INTERVAL '30 days',
        updated_at                    = NOW()
    WHERE id = p_user_id;
  END IF;

  GET DIAGNOSTICS v_rows_affected = ROW_COUNT;

  IF v_rows_affected = 0 THEN
    RETURN json_build_object('success', false, 'error', 'User not found or no rows updated.');
  END IF;

  INSERT INTO public.kyc_audit_logs (
    actor_id, target_user_id, actor_ref_hash, target_ref_hash, action, reason
  )
  VALUES (
    auth.uid(),
    p_user_id,
    public.audit_user_ref_hash(auth.uid()),
    public.audit_user_ref_hash(p_user_id),
    v_action,
    p_rejection_reason
  );

  RETURN json_build_object('success', true, 'affected', v_rows_affected);
EXCEPTION WHEN OTHERS THEN
  RETURN json_build_object('success', false, 'error', SQLERRM);
END;
$$;

REVOKE ALL ON FUNCTION public.admin_update_kyc_status(UUID, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_update_kyc_status(UUID, TEXT, TEXT) TO authenticated;

-- Controlled withdrawal of a pending KYC submission (BUG-07 / BUG-09)
CREATE OR REPLACE FUNCTION public.withdraw_kyc_submission(p_user_id UUID)
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_profile RECORD;
  v_key TEXT;
  v_val JSONB;
  v_path TEXT;
  v_paths TEXT[] := ARRAY[]::TEXT[];
BEGIN
  IF p_user_id IS NULL THEN
    RETURN json_build_object('success', false, 'error', 'User ID is required.');
  END IF;

  SELECT id, verification_status, documents
  INTO v_profile
  FROM public.profiles
  WHERE id = p_user_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'Profile not found.');
  END IF;

  IF v_profile.verification_status IS DISTINCT FROM 'pending' THEN
    RETURN json_build_object(
      'success', false,
      'code', 'NOT_PENDING',
      'error', 'Only pending KYC applications can be withdrawn.'
    );
  END IF;

  IF v_profile.documents IS NOT NULL AND jsonb_typeof(v_profile.documents) = 'object' THEN
    FOR v_key, v_val IN SELECT key, value FROM jsonb_each(v_profile.documents) LOOP
      IF jsonb_typeof(v_val) = 'string' THEN
        v_path := v_val #>> '{}';
        IF v_path LIKE ('verification/' || p_user_id::text || '/%') THEN
          v_paths := array_append(v_paths, v_path);
          INSERT INTO public.kyc_deletion_queue (
            user_id, user_ref_hash, bucket_id, object_path, doc_key, reason, status, next_retry_at
          )
          VALUES (
            p_user_id,
            public.audit_user_ref_hash(p_user_id),
            'identity_docs',
            v_path,
            v_key,
            'user_withdraw_pending',
            'pending',
            NOW()
          )
          ON CONFLICT (bucket_id, object_path) WHERE status IN ('pending', 'processing', 'failed')
          DO NOTHING;
        END IF;
      END IF;
    END LOOP;
  END IF;

  UPDATE public.profiles
  SET verification_status           = 'unset',
      is_verified                   = false,
      document_verified             = false,
      verification_rejection_reason = NULL,
      kyc_score                     = 0,
      face_match_score              = NULL,
      kyc_auto_status               = 'pending',
      extracted_data                = '{}'::jsonb,
      kyc_reviewed_at               = NULL,
      documents_retain_until        = NULL,
      documents                     = '{}'::jsonb,
      updated_at                    = NOW()
  WHERE id = p_user_id;

  INSERT INTO public.kyc_audit_logs (
    actor_id, target_user_id, actor_ref_hash, target_ref_hash, action, reason
  )
  VALUES (
    p_user_id,
    p_user_id,
    public.audit_user_ref_hash(p_user_id),
    public.audit_user_ref_hash(p_user_id),
    'user_withdraw_pending',
    'User withdrew pending KYC application before approval'
  );

  RETURN json_build_object('success', true, 'paths', to_json(v_paths));
EXCEPTION WHEN OTHERS THEN
  RETURN json_build_object('success', false, 'error', SQLERRM);
END;
$$;

REVOKE ALL ON FUNCTION public.withdraw_kyc_submission(UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.withdraw_kyc_submission(UUID) TO service_role;

-- ─── 5. BUG-03 / BUG-04 / #17: Profile Schema Constraints & Trigger Guards ────
ALTER TABLE public.profiles
  ADD COLUMN IF NOT EXISTS deletion_requested_at TIMESTAMPTZ;

ALTER TABLE public.profiles
  DROP CONSTRAINT IF EXISTS valid_notification_preferences;

ALTER TABLE public.profiles
  ADD CONSTRAINT valid_notification_preferences CHECK (
    jsonb_typeof(notification_preferences) = 'object'
    AND notification_preferences ? 'email'
    AND notification_preferences ? 'push'
    AND jsonb_typeof(notification_preferences->'email') = 'boolean'
    AND jsonb_typeof(notification_preferences->'push') = 'boolean'
  );

CREATE OR REPLACE FUNCTION public.queue_kyc_object_deletion(
  p_user_id UUID,
  p_path TEXT,
  p_doc_key TEXT,
  p_reason TEXT
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
BEGIN
  IF pg_trigger_depth() < 1 THEN
    RAISE EXCEPTION 'Unauthorized: internal trigger helper only.';
  END IF;

  INSERT INTO public.kyc_deletion_queue (
    user_id, user_ref_hash, bucket_id, object_path, doc_key, reason, status, next_retry_at
  )
  VALUES (
    p_user_id,
    public.audit_user_ref_hash(p_user_id),
    'identity_docs',
    p_path,
    p_doc_key,
    p_reason,
    'pending',
    NOW()
  )
  ON CONFLICT (bucket_id, object_path) WHERE status IN ('pending', 'processing', 'failed')
  DO NOTHING;
END;
$$;

REVOKE ALL ON FUNCTION public.queue_kyc_object_deletion(UUID, TEXT, TEXT, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.queue_kyc_object_deletion(UUID, TEXT, TEXT, TEXT) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.protect_kyc_fields()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_uid TEXT;
  v_prefix TEXT;
  v_key TEXT;
  v_value JSONB;
  v_path TEXT;
  v_old_path TEXT;
BEGIN
  -- Restrict ONLY direct anon/authenticated client queries (not SECURITY DEFINER RPCs or service_role)
  IF current_user IN ('anon', 'authenticated')
     AND NOT COALESCE(public.has_permission(auth.uid(), 'users.verify'), false) THEN

    IF TG_OP = 'INSERT' THEN
      IF NEW.verification_status IS DISTINCT FROM 'unset' THEN
        RAISE EXCEPTION 'Unauthorized: client-created profiles must start with verification_status unset.';
      END IF;
      IF NEW.is_verified IS TRUE OR NEW.document_verified IS TRUE THEN
        RAISE EXCEPTION 'Unauthorized: clients cannot set verification flags on insert.';
      END IF;
      IF NEW.kyc_score IS DISTINCT FROM 0 THEN
        RAISE EXCEPTION 'Unauthorized: kyc_score on insert must match schema default (0).';
      END IF;
      IF NEW.kyc_auto_status IS DISTINCT FROM 'pending' THEN
        RAISE EXCEPTION 'Unauthorized: kyc_auto_status on insert must match schema default (pending).';
      END IF;
      IF NEW.face_match_score IS NOT NULL THEN
        RAISE EXCEPTION 'Unauthorized: face_match_score on insert must be NULL.';
      END IF;
      IF NEW.extracted_data IS DISTINCT FROM '{}'::JSONB THEN
        RAISE EXCEPTION 'Unauthorized: extracted_data on insert must match schema default ({}).';
      END IF;
      IF NEW.kyc_reviewed_at IS NOT NULL OR NEW.documents_retain_until IS NOT NULL THEN
        RAISE EXCEPTION 'Unauthorized: clients cannot set review or retention timestamps.';
      END IF;
      IF NEW.deletion_requested_at IS NOT NULL THEN
        RAISE EXCEPTION 'Unauthorized: clients cannot set deletion_requested_at directly.';
      END IF;

      IF NEW.documents IS NOT NULL THEN
        IF jsonb_typeof(NEW.documents) IS DISTINCT FROM 'object' THEN
          RAISE EXCEPTION 'Unauthorized: documents must be a JSON object.';
        END IF;

        v_uid := auth.uid()::TEXT;
        v_prefix := 'verification/' || v_uid || '/';

        FOR v_key, v_value IN SELECT key, value FROM jsonb_each(NEW.documents) LOOP
          IF v_key NOT IN ('aadhaar', 'pan', 'selfie') THEN
            RAISE EXCEPTION 'Unauthorized: unsupported KYC document key %.', v_key;
          END IF;
          IF v_value = 'null'::JSONB THEN CONTINUE; END IF;
          IF jsonb_typeof(v_value) <> 'string' THEN
            RAISE EXCEPTION 'Unauthorized: each KYC document path must be a string or null.';
          END IF;
          v_path := v_value #>> '{}';
          IF left(v_path, length(v_prefix)) <> v_prefix
             OR position('..' IN v_path) > 0
             OR position('//' IN v_path) > 0
             OR position(chr(92) IN v_path) > 0 THEN
            RAISE EXCEPTION 'Unauthorized: document path does not belong to the authenticated user.';
          END IF;
        END LOOP;
      END IF;

    ELSIF TG_OP = 'UPDATE' THEN
      IF NEW.deletion_requested_at IS DISTINCT FROM OLD.deletion_requested_at THEN
        RAISE EXCEPTION 'Unauthorized: deletion_requested_at is managed by the server.';
      END IF;

      IF OLD.deletion_requested_at IS NOT NULL THEN
        RAISE EXCEPTION 'Account deletion is already in progress.';
      END IF;

      IF OLD.verification_status IN ('approved', 'rejected')
         AND NEW.documents IS DISTINCT FROM OLD.documents THEN
        RAISE EXCEPTION 'Unauthorized: document paths cannot be changed after a final KYC decision.';
      END IF;

      IF NEW.verification_status IS DISTINCT FROM OLD.verification_status THEN
        IF NEW.verification_status IS NULL THEN
          RAISE EXCEPTION 'Unauthorized: clients cannot set verification_status to NULL.';
        END IF;
        IF NEW.verification_status <> 'pending' THEN
          RAISE EXCEPTION 'Unauthorized: clients may only set verification_status to pending.';
        END IF;
        IF OLD.verification_status IN ('approved', 'rejected') THEN
          RAISE EXCEPTION 'Unauthorized: verification_status cannot change after a final decision.';
        END IF;
      END IF;

      IF NEW.is_verified IS DISTINCT FROM OLD.is_verified THEN
        RAISE EXCEPTION 'Unauthorized: clients cannot modify is_verified.';
      END IF;
      IF NEW.document_verified IS DISTINCT FROM OLD.document_verified THEN
        RAISE EXCEPTION 'Unauthorized: clients cannot modify document_verified.';
      END IF;
      IF NEW.kyc_score IS DISTINCT FROM OLD.kyc_score THEN
        RAISE EXCEPTION 'Unauthorized: clients cannot modify kyc_score.';
      END IF;
      IF NEW.kyc_auto_status IS DISTINCT FROM OLD.kyc_auto_status THEN
        RAISE EXCEPTION 'Unauthorized: clients cannot modify kyc_auto_status.';
      END IF;
      IF NEW.face_match_score IS DISTINCT FROM OLD.face_match_score THEN
        RAISE EXCEPTION 'Unauthorized: clients cannot modify face_match_score.';
      END IF;
      IF NEW.extracted_data IS DISTINCT FROM OLD.extracted_data THEN
        RAISE EXCEPTION 'Unauthorized: clients cannot modify extracted_data.';
      END IF;
      IF NEW.kyc_reviewed_at IS DISTINCT FROM OLD.kyc_reviewed_at
         OR NEW.documents_retain_until IS DISTINCT FROM OLD.documents_retain_until THEN
        RAISE EXCEPTION 'Unauthorized: clients cannot modify KYC review or retention timestamps.';
      END IF;

      IF (NEW.documents IS DISTINCT FROM OLD.documents)
         OR (NEW.verification_status IS DISTINCT FROM OLD.verification_status AND NEW.verification_status = 'pending') THEN
        IF NEW.documents IS NULL OR jsonb_typeof(NEW.documents) IS DISTINCT FROM 'object' THEN
          RAISE EXCEPTION 'Unauthorized: documents must remain a non-null JSON object.';
        END IF;
        IF jsonb_typeof(NEW.documents->'aadhaar') IS DISTINCT FROM 'string'
           OR jsonb_typeof(NEW.documents->'selfie') IS DISTINCT FROM 'string' THEN
          RAISE EXCEPTION 'Unauthorized: pending KYC requires Aadhaar and selfie document paths.';
        END IF;

        v_uid := auth.uid()::TEXT;
        v_prefix := 'verification/' || v_uid || '/';

        FOR v_key, v_value IN SELECT key, value FROM jsonb_each(NEW.documents) LOOP
          IF v_key NOT IN ('aadhaar', 'pan', 'selfie') THEN
            RAISE EXCEPTION 'Unauthorized: unsupported KYC document key %.', v_key;
          END IF;
          IF v_value = 'null'::JSONB THEN CONTINUE; END IF;
          IF jsonb_typeof(v_value) <> 'string' THEN
            RAISE EXCEPTION 'Unauthorized: each KYC document path must be a string or null.';
          END IF;
          v_path := v_value #>> '{}';
          IF left(v_path, length(v_prefix)) <> v_prefix
             OR position('..' IN v_path) > 0
             OR position('//' IN v_path) > 0
             OR position(chr(92) IN v_path) > 0 THEN
            RAISE EXCEPTION 'Unauthorized: document path does not belong to the authenticated user.';
          END IF;
        END LOOP;

        -- BUG-07 / BUG-09: Whenever documents change on submission/replacement,
        -- automatically clear stale AI scores/flags & set 30d pending retention deadline,
        -- and queue superseded old Storage objects so nothing leaks orphaned.
        NEW.is_verified := false;
        NEW.document_verified := false;
        NEW.verification_rejection_reason := NULL;
        NEW.kyc_score := 0;
        NEW.face_match_score := NULL;
        NEW.kyc_auto_status := 'pending';
        NEW.extracted_data := '{}'::jsonb;
        NEW.kyc_reviewed_at := NULL;
        NEW.documents_retain_until := NOW() + INTERVAL '30 days';

        IF OLD.documents IS NOT NULL AND jsonb_typeof(OLD.documents) = 'object' THEN
          FOR v_key, v_value IN SELECT key, value FROM jsonb_each(OLD.documents) LOOP
            IF jsonb_typeof(v_value) = 'string' THEN
              v_old_path := v_value #>> '{}';
              IF v_old_path LIKE (v_prefix || '%')
                 AND COALESCE(NEW.documents ->> v_key, '') <> v_old_path THEN
                PERFORM public.queue_kyc_object_deletion(
                  OLD.id,
                  v_old_path,
                  v_key,
                  'replaced_submission'
                );
              END IF;
            END IF;
          END LOOP;
        END IF;
      END IF;
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

-- ─── 6. BUG-14 / AUD-03: Food Listings Privilege & Safety Field Enforcement ──
-- Strip ALL inherited table and column grants for PUBLIC/anon/authenticated first
DO $$
DECLARE
  r RECORD;
BEGIN
  REVOKE ALL ON TABLE public.food_listings FROM PUBLIC, anon, authenticated;

  FOR r IN
    SELECT DISTINCT grantee, privilege_type, column_name
    FROM information_schema.column_privileges
    WHERE table_schema = 'public'
      AND table_name = 'food_listings'
      AND grantee IN ('PUBLIC', 'anon', 'authenticated')
      AND privilege_type IN ('INSERT', 'UPDATE', 'SELECT')
  LOOP
    EXECUTE format(
      'REVOKE %s (%I) ON TABLE public.food_listings FROM %I',
      r.privilege_type,
      r.column_name,
      r.grantee
    );
  END LOOP;
END;
$$;

GRANT SELECT ON TABLE public.food_listings TO authenticated;

-- Clients may ONLY insert safe donor-owned columns (never status or AI safety metrics)
GRANT INSERT (
  id,
  donor_id,
  title,
  food_category,
  quantity_description,
  image_url,
  expiry_time,
  pickup_window,
  pickup_window_start,
  pickup_window_end,
  location_name,
  pickup_lat,
  pickup_lng,
  latitude,
  longitude
) ON TABLE public.food_listings TO authenticated;

-- Clients may ONLY update non-safety descriptive fields on unreserved active listings
GRANT UPDATE (
  title,
  quantity_description,
  food_category,
  location_name,
  image_url,
  pickup_window,
  updated_at
) ON TABLE public.food_listings TO authenticated;

GRANT ALL PRIVILEGES ON TABLE public.food_listings TO service_role;

CREATE OR REPLACE FUNCTION public.check_listing_client_write_allowed(
  p_user_id UUID,
  p_listing_id UUID DEFAULT NULL
)
RETURNS TABLE(is_deleting BOOLEAN, has_active_request BOOLEAN)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
BEGIN
  IF pg_trigger_depth() < 1 THEN
    RAISE EXCEPTION 'Unauthorized: internal trigger helper only.';
  END IF;

  RETURN QUERY
  SELECT
    EXISTS (
      SELECT 1 FROM public.profiles p
      WHERE p.id = p_user_id AND p.deletion_requested_at IS NOT NULL
    ) AS is_deleting,
    CASE
      WHEN p_listing_id IS NULL THEN FALSE
      ELSE EXISTS (
        SELECT 1 FROM public.food_requests fr
        WHERE fr.listing_id = p_listing_id
          AND fr.status NOT IN (
            'cancelled'::public.request_status,
            'rejected'::public.request_status,
            'delivered'::public.request_status,
            'completed'::public.request_status
          )
      )
    END AS has_active_request;
END;
$$;

REVOKE ALL ON FUNCTION public.check_listing_client_write_allowed(UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.check_listing_client_write_allowed(UUID, UUID) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.protect_food_listing_safety_fields()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_ctx RECORD;
BEGIN
  -- Restrict ONLY direct anon/authenticated client writes; allow trusted SECURITY DEFINER RPCs & service_role
  IF current_user IN ('anon', 'authenticated')
     AND NOT COALESCE(public.has_permission(auth.uid(), 'food.update_all'), false) THEN

    SELECT * INTO v_ctx
    FROM public.check_listing_client_write_allowed(
      auth.uid(),
      CASE WHEN TG_OP = 'UPDATE' THEN OLD.id ELSE NULL END
    );

    IF v_ctx.is_deleting THEN
      RAISE EXCEPTION 'Account deletion is in progress; new listings or edits are blocked.';
    END IF;

    IF TG_OP = 'INSERT' THEN
      IF NEW.donor_id IS DISTINCT FROM auth.uid() THEN
        RAISE EXCEPTION 'Unauthorized: donor_id must match the authenticated user.';
      END IF;
      IF NEW.status IS DISTINCT FROM 'active'::public.listing_status THEN
        RAISE EXCEPTION 'Unauthorized: new listings must start in active status.';
      END IF;
      IF NEW.estimated_safe_hours IS NOT NULL
         OR NEW.spoilage_risk IS NOT NULL
         OR NEW.ai_confidence_score IS NOT NULL
         OR NEW.priority_score IS NOT NULL
         OR NEW.detected_items IS NOT NULL
         OR NEW.freshness_score IS NOT NULL
         OR NEW.quality_status IS NOT NULL THEN
        RAISE EXCEPTION 'Unauthorized: food safety scores and estimates cannot be supplied by the client.';
      END IF;
      IF NEW.expiry_time IS NULL OR NEW.expiry_time <= NOW() THEN
        RAISE EXCEPTION 'expiry_time must be in the future.';
      END IF;
      IF NEW.expiry_time > NOW() + INTERVAL '75 days' THEN
        RAISE EXCEPTION 'expiry_time exceeds maximum allowed shelf-life window.';
      END IF;
      IF NEW.pickup_window_end IS NOT NULL AND NEW.pickup_window_end > NEW.expiry_time THEN
        RAISE EXCEPTION 'pickup_window_end cannot extend past food expiry_time.';
      END IF;
      IF NEW.pickup_window_start IS NOT NULL AND NEW.pickup_window_end IS NOT NULL
         AND NEW.pickup_window_end <= NEW.pickup_window_start THEN
        RAISE EXCEPTION 'pickup_window_end must be after pickup_window_start.';
      END IF;

    ELSIF TG_OP = 'UPDATE' THEN
      IF OLD.status <> 'active'::public.listing_status THEN
        RAISE EXCEPTION 'Listings cannot be edited once reserved, completed, expired, or cancelled.';
      END IF;
      IF v_ctx.has_active_request THEN
        RAISE EXCEPTION 'Listings cannot be modified while an active food request exists.';
      END IF;
      IF NEW.donor_id IS DISTINCT FROM OLD.donor_id
         OR NEW.status IS DISTINCT FROM OLD.status
         OR NEW.expiry_time IS DISTINCT FROM OLD.expiry_time
         OR NEW.pickup_window_start IS DISTINCT FROM OLD.pickup_window_start
         OR NEW.pickup_window_end IS DISTINCT FROM OLD.pickup_window_end
         OR NEW.estimated_safe_hours IS DISTINCT FROM OLD.estimated_safe_hours
         OR NEW.spoilage_risk IS DISTINCT FROM OLD.spoilage_risk
         OR NEW.ai_confidence_score IS DISTINCT FROM OLD.ai_confidence_score
         OR NEW.priority_score IS DISTINCT FROM OLD.priority_score
         OR NEW.detected_items IS DISTINCT FROM OLD.detected_items
         OR NEW.freshness_score IS DISTINCT FROM OLD.freshness_score
         OR NEW.quality_status IS DISTINCT FROM OLD.quality_status THEN
        RAISE EXCEPTION 'Unauthorized: safety estimates, expiry, and lifecycle status cannot be altered directly by clients.';
      END IF;
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_protect_food_listing_safety_fields ON public.food_listings;
CREATE TRIGGER trg_protect_food_listing_safety_fields
  BEFORE INSERT OR UPDATE ON public.food_listings
  FOR EACH ROW
  EXECUTE FUNCTION public.protect_food_listing_safety_fields();

-- BUG-05 / BUG-12: validate_future_expiry() from 20260426000000 checked expiry_time <= NOW()
-- on EVERY UPDATE, blocking status -> expired transitions once real time passed expiry_time.
CREATE OR REPLACE FUNCTION public.validate_future_expiry()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = pg_catalog, public
AS $$
BEGIN
  IF TG_OP = 'INSERT'
     OR (TG_OP = 'UPDATE' AND NEW.expiry_time IS DISTINCT FROM OLD.expiry_time) THEN
    IF NEW.expiry_time IS NOT NULL AND NEW.expiry_time <= NOW() THEN
      RAISE EXCEPTION 'expiry_time must be in the future';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

-- ─── 7. BUG-11 / BUG-12: Unsafe Disposal Default FALSE + Stages + Expiry Guard
ALTER TABLE public.volunteer_tasks
  ADD COLUMN IF NOT EXISTS disposal_stage TEXT CHECK (disposal_stage IN ('quarantined', 'disposal_planned', 'disposal_completed')),
  ADD COLUMN IF NOT EXISTS disposal_self_attested_at TIMESTAMPTZ;

GRANT SELECT (
  disposal_stage,
  disposal_self_attested_at
) ON TABLE public.volunteer_tasks TO authenticated;

DROP FUNCTION IF EXISTS public.report_unsafe_food_handoff(UUID, UUID, TEXT, TEXT, BOOLEAN);
DROP FUNCTION IF EXISTS public.report_unsafe_food_handoff(UUID, UUID, TEXT, TEXT, BOOLEAN, TEXT);

CREATE OR REPLACE FUNCTION public.report_unsafe_food_handoff(
  p_task_id UUID,
  p_volunteer_id UUID,
  p_reason TEXT,
  p_notes TEXT DEFAULT NULL,
  p_disposal_confirmed BOOLEAN DEFAULT FALSE,
  p_disposal_stage TEXT DEFAULT 'quarantined'
)
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_task_meta RECORD;
  v_task RECORD;
  v_request RECORD;
  v_listing RECORD;
  v_volunteer_status TEXT;
  v_volunteer_name TEXT;
  v_clean_reason TEXT;
  v_clean_notes TEXT;
  v_clean_stage TEXT;
  v_combined_reason TEXT;
BEGIN
  IF auth.uid() IS DISTINCT FROM p_volunteer_id THEN
    RETURN json_build_object('success', false, 'error', 'Identity mismatch: you can only report safety issues on your own tasks.');
  END IF;

  SELECT verification_status, full_name
  INTO v_volunteer_status, v_volunteer_name
  FROM public.profiles
  WHERE id = auth.uid() AND role = 'volunteer'::public.user_role;

  IF NOT FOUND OR v_volunteer_status IS DISTINCT FROM 'approved' THEN
    RETURN json_build_object('success', false, 'error', 'Unauthorized: only KYC-approved volunteers can report unsafe handoffs.');
  END IF;

  -- BUG-11: Default is FALSE; caller must explicitly confirm quarantine/withholding
  IF p_disposal_confirmed IS DISTINCT FROM TRUE THEN
    RETURN json_build_object('success', false, 'error', 'Please confirm the expired or unsafe food will not be distributed and will be safely handled.');
  END IF;

  v_clean_stage := LOWER(btrim(COALESCE(p_disposal_stage, 'quarantined')));
  IF v_clean_stage NOT IN ('quarantined', 'disposal_planned', 'disposal_completed') THEN
    RETURN json_build_object('success', false, 'error', 'Invalid disposal stage. Use quarantined, disposal_planned, or disposal_completed.');
  END IF;

  v_clean_reason := NULLIF(btrim(COALESCE(p_reason, '')), '');
  IF v_clean_reason IS NULL THEN
    RETURN json_build_object('success', false, 'error', 'A food safety reason is required.');
  END IF;

  v_clean_notes := NULLIF(btrim(COALESCE(p_notes, '')), '');
  v_combined_reason := 'UNSAFE_HANDOFF (' || left(v_clean_reason, 120) || ')' ||
    CASE WHEN v_clean_notes IS NOT NULL THEN ': ' || left(v_clean_notes, 500) ELSE '' END;

  -- Canonical lock order (BUG-13): resolve IDs unlocked, then lock listings -> requests -> tasks
  SELECT vt.id AS task_id, vt.request_id, fr.listing_id
  INTO v_task_meta
  FROM public.volunteer_tasks vt
  JOIN public.food_requests fr ON fr.id = vt.request_id
  WHERE vt.id = p_task_id;

  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'Task not found or associated food request missing.');
  END IF;

  SELECT * INTO v_listing FROM public.food_listings WHERE id = v_task_meta.listing_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'Associated food listing not found.');
  END IF;

  SELECT * INTO v_request FROM public.food_requests WHERE id = v_task_meta.request_id FOR UPDATE;
  SELECT * INTO v_task FROM public.volunteer_tasks WHERE id = p_task_id AND volunteer_id = p_volunteer_id FOR UPDATE;

  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'Task not found or you are not assigned to this task.');
  END IF;

  IF v_task.status = 'cancelled'::public.volunteer_status AND v_task.unsafe_handoff_at IS NOT NULL THEN
    -- Allow transitioning self-attested disposal stage forward safely
    IF v_clean_stage <> COALESCE(v_task.disposal_stage, 'quarantined') THEN
      UPDATE public.volunteer_tasks
      SET disposal_stage = v_clean_stage,
          disposal_self_attested_at = NOW(),
          updated_at = NOW()
      WHERE id = v_task.id;
    END IF;

    RETURN json_build_object(
      'success', true,
      'already_recorded', true,
      'disposal_stage', v_clean_stage,
      'task_status', 'cancelled',
      'listing_status', 'expired'
    );
  END IF;

  IF v_task.status IN ('delivered'::public.volunteer_status, 'completed'::public.volunteer_status) THEN
    RETURN json_build_object('success', false, 'error', 'Cannot mark a completed delivery as an unsafe handoff.');
  END IF;

  IF v_task.status NOT IN ('assigned'::public.volunteer_status, 'picked_up'::public.volunteer_status) THEN
    RETURN json_build_object('success', false, 'error', 'Task cannot be closed for unsafe food in its current status (' || v_task.status::text || ').');
  END IF;

  IF v_listing.status <> 'cancelled'::public.listing_status THEN
    UPDATE public.food_listings
    SET status = 'expired'::public.listing_status,
        updated_at = NOW()
    WHERE id = v_listing.id;
  END IF;

  UPDATE public.volunteer_tasks
  SET status                    = 'cancelled'::public.volunteer_status,
      cancellation_reason       = v_combined_reason,
      cancelled_at              = NOW(),
      unsafe_handoff_at         = NOW(),
      unsafe_handoff_reason     = left(v_clean_reason, 120),
      disposal_confirmed        = TRUE,
      disposal_stage            = v_clean_stage,
      disposal_self_attested_at = NOW(),
      pickup_qr_token           = NULL,
      delivery_qr_token         = NULL,
      pickup_qr_used            = TRUE,
      delivery_qr_used          = TRUE,
      pickup_qr_expires_at      = NOW(),
      delivery_qr_expires_at    = NOW(),
      updated_at                = NOW()
  WHERE id IN (
    SELECT id FROM public.volunteer_tasks
    WHERE id = v_task.id
       OR (request_id = v_request.id AND status NOT IN ('cancelled'::public.volunteer_status, 'delivered'::public.volunteer_status, 'completed'::public.volunteer_status))
    ORDER BY id
  );

  UPDATE public.food_requests
  SET status = 'cancelled'::public.request_status,
      updated_at = NOW()
  WHERE id = v_request.id
    AND status NOT IN ('cancelled'::public.request_status, 'delivered'::public.request_status, 'completed'::public.request_status);

  INSERT INTO public.notifications (user_id, title, message, type, link)
  VALUES
    (
      v_listing.donor_id,
      'Food Safety Hold — Delivery Halted',
      'Volunteer (' || COALESCE(v_volunteer_name, 'Assigned Courier') || ') reported "' || COALESCE(v_listing.title, 'Food Listing') || '" as unsafe/expired (' || left(v_clean_reason, 120) || ', stage: ' || v_clean_stage || '). Delivery was halted for food safety.',
      'status_update',
      '/listings'
    ),
    (
      v_request.receiver_id,
      'Delivery Cancelled — Food Safety Hold',
      'Your delivery for "' || COALESCE(v_listing.title, 'Food Listing') || '" was halted because the food expired or was unsafe (' || left(v_clean_reason, 120) || ').',
      'status_update',
      '/requests'
    );

  RETURN json_build_object(
    'success', true,
    'unsafe_handoff_recorded', true,
    'disposal_stage', v_clean_stage,
    'task_status', 'cancelled',
    'listing_status', 'expired'
  );
EXCEPTION WHEN OTHERS THEN
  RETURN json_build_object('success', false, 'error', 'Database error: ' || SQLERRM);
END;
$$;

REVOKE ALL ON FUNCTION public.report_unsafe_food_handoff(UUID, UUID, TEXT, TEXT, BOOLEAN, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.report_unsafe_food_handoff(UUID, UUID, TEXT, TEXT, BOOLEAN, TEXT) TO authenticated;

-- ─── 8. BUG-05 / BUG-12 / BUG-13: Standard Lock Order Across Lifecycle RPCs ──
-- Helper expression rule applied cleanly everywhere:
-- Locks ALWAYS follow: profiles (if locked) -> food_listings -> food_requests -> volunteer_tasks

CREATE OR REPLACE FUNCTION public.is_listing_reactivable(p_listing public.food_listings)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SET search_path = pg_catalog, public
AS $$
  SELECT p_listing.expiry_time IS NOT NULL
     AND p_listing.expiry_time > NOW()
     AND (p_listing.pickup_window_end IS NULL OR p_listing.pickup_window_end > NOW())
     AND p_listing.status NOT IN ('expired'::public.listing_status, 'cancelled'::public.listing_status, 'completed'::public.listing_status)
     AND NOT EXISTS (
       SELECT 1
       FROM public.volunteer_tasks vt
       JOIN public.food_requests fr ON fr.id = vt.request_id
       WHERE fr.listing_id = p_listing.id
         AND vt.unsafe_handoff_at IS NOT NULL
     );
$$;

CREATE OR REPLACE FUNCTION public.release_listing_on_cancel()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_listing public.food_listings%ROWTYPE;
BEGIN
  IF NEW.status IN ('cancelled'::public.request_status, 'rejected'::public.request_status)
     AND OLD.status NOT IN ('cancelled'::public.request_status, 'rejected'::public.request_status) THEN
    SELECT * INTO v_listing
    FROM public.food_listings
    WHERE id = NEW.listing_id
    FOR UPDATE;

    IF FOUND AND v_listing.status = 'reserved'::public.listing_status THEN
      IF NOT EXISTS (
        SELECT 1 FROM public.food_requests
        WHERE listing_id = NEW.listing_id
          AND id <> NEW.id
          AND status NOT IN ('cancelled'::public.request_status, 'rejected'::public.request_status, 'delivered'::public.request_status, 'completed'::public.request_status)
      ) THEN
        UPDATE public.food_listings
        SET status = CASE
              WHEN public.is_listing_reactivable(v_listing)
              THEN 'active'::public.listing_status
              ELSE 'expired'::public.listing_status
            END,
            updated_at = NOW()
        WHERE id = NEW.listing_id;
      END IF;
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.reserve_listing_on_request()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_listing public.food_listings%ROWTYPE;
  v_deleting_user UUID;
BEGIN
  -- Lock profiles consistently first (ordered by UUID), then food_listings (BUG-03 / BUG-13)
  SELECT fl.donor_id INTO v_deleting_user
  FROM public.food_listings fl WHERE fl.id = NEW.listing_id;

  PERFORM 1 FROM public.profiles
  WHERE id IN (NEW.receiver_id, v_deleting_user)
  ORDER BY id
  FOR UPDATE;

  IF EXISTS (
    SELECT 1 FROM public.profiles
    WHERE id IN (NEW.receiver_id, v_deleting_user)
      AND deletion_requested_at IS NOT NULL
  ) THEN
    RAISE EXCEPTION 'Cannot create request while donor or receiver account deletion is in progress.';
  END IF;

  SELECT * INTO v_listing
  FROM public.food_listings
  WHERE id = NEW.listing_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Food listing no longer exists.';
  END IF;

  IF v_listing.status <> 'active'::public.listing_status THEN
    RAISE EXCEPTION 'Food listing is not available (status: %).', v_listing.status;
  END IF;

  IF NOT public.is_listing_reactivable(v_listing) THEN
    UPDATE public.food_listings
    SET status = 'expired'::public.listing_status, updated_at = NOW()
    WHERE id = v_listing.id;
    RAISE EXCEPTION 'Food listing has passed its safety expiry or pickup window.';
  END IF;

  IF NEW.receiver_id = v_listing.donor_id THEN
    RAISE EXCEPTION 'Donors cannot request their own listings.';
  END IF;

  UPDATE public.food_listings
  SET status = 'reserved'::public.listing_status, updated_at = NOW()
  WHERE id = v_listing.id;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.auto_dispatch_closest_volunteer()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_volunteer_id UUID;
  v_target_title TEXT;
  v_pickup_lat FLOAT8;
  v_pickup_lng FLOAT8;
BEGIN
  IF pg_trigger_depth() > 1 THEN RETURN NEW; END IF;

  SELECT pickup_lat, pickup_lng, title
  INTO v_pickup_lat, v_pickup_lng, v_target_title
  FROM public.food_listings
  WHERE id = NEW.listing_id;

  IF NEW.drop_lat IS NOT NULL AND NEW.drop_lng IS NOT NULL THEN
    SELECT id INTO v_volunteer_id
    FROM public.profiles
    WHERE role = 'volunteer'::public.user_role
      AND verification_status = 'approved'
      AND deletion_requested_at IS NULL
      AND location_lat IS NOT NULL
      AND location_lng IS NOT NULL
      AND id <> NEW.receiver_id
      AND (
        SELECT COUNT(*)
        FROM public.volunteer_tasks
        WHERE volunteer_id = profiles.id
          AND status IN ('assigned'::public.volunteer_status, 'picked_up'::public.volunteer_status, 'pending_acceptance'::public.volunteer_status)
      ) < 3
    ORDER BY (
      POW(location_lat - COALESCE(v_pickup_lat, NEW.drop_lat), 2) +
      POW(location_lng - COALESCE(v_pickup_lng, NEW.drop_lng), 2)
    ) ASC
    LIMIT 1;
  END IF;

  IF v_volunteer_id IS NOT NULL THEN
    INSERT INTO public.volunteer_tasks (request_id, volunteer_id, status, created_at, updated_at)
    VALUES (NEW.id, v_volunteer_id, 'pending_acceptance'::public.volunteer_status, NOW(), NOW());

    UPDATE public.food_requests
    SET status = 'assigned'::public.request_status, updated_at = NOW()
    WHERE id = NEW.id;

    INSERT INTO public.notifications (user_id, title, message, type, link)
    VALUES (
      v_volunteer_id,
      'New Dispatch Ping!',
      'You have been automatically assigned a new pickup: ' || COALESCE(v_target_title, 'Food Donation') || '. Please accept or decline.',
      'task_assigned',
      '/tasks'
    );
  ELSE
    INSERT INTO public.volunteer_tasks (request_id, volunteer_id, status, created_at, updated_at)
    VALUES (NEW.id, NULL, 'open'::public.volunteer_status, NOW(), NOW());
  END IF;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.claim_volunteer_task(
  p_request_id UUID,
  p_volunteer_id UUID
)
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_vol_profile RECORD;
  v_listing_id UUID;
  v_listing public.food_listings%ROWTYPE;
  v_request public.food_requests%ROWTYPE;
  v_task public.volunteer_tasks%ROWTYPE;
  v_new_task_id UUID;
BEGIN
  IF auth.uid() IS DISTINCT FROM p_volunteer_id THEN
    RETURN json_build_object('success', false, 'error', 'Identity mismatch: you can only claim tasks as yourself.');
  END IF;

  -- Lock order step 1: profiles
  SELECT id, role, verification_status, deletion_requested_at
  INTO v_vol_profile
  FROM public.profiles
  WHERE id = p_volunteer_id
  FOR UPDATE;

  IF NOT FOUND
     OR v_vol_profile.role IS DISTINCT FROM 'volunteer'::public.user_role
     OR v_vol_profile.verification_status IS DISTINCT FROM 'approved' THEN
    RETURN json_build_object('success', false, 'error', 'Unauthorized: Only KYC-approved volunteers can claim tasks.');
  END IF;

  IF v_vol_profile.deletion_requested_at IS NOT NULL THEN
    RETURN json_build_object('success', false, 'error', 'Cannot claim tasks while account deletion is in progress.');
  END IF;

  SELECT listing_id INTO v_listing_id FROM public.food_requests WHERE id = p_request_id;
  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'This food request no longer exists.');
  END IF;

  -- Lock order step 2 -> 3 -> 4: food_listings -> food_requests -> volunteer_tasks
  SELECT * INTO v_listing FROM public.food_listings WHERE id = v_listing_id FOR UPDATE;
  SELECT * INTO v_request FROM public.food_requests WHERE id = p_request_id FOR UPDATE;

  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'This food request no longer exists.');
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.profiles
    WHERE id IN (v_listing.donor_id, v_request.receiver_id)
      AND deletion_requested_at IS NOT NULL
  ) THEN
    RETURN json_build_object('success', false, 'error', 'This delivery is no longer available due to an account closure.');
  END IF;

  IF v_request.status <> 'pending'::public.request_status THEN
    RETURN json_build_object('success', false, 'error', 'This request has already been assigned to another volunteer.');
  END IF;

  IF v_listing.expiry_time IS NULL OR v_listing.expiry_time <= NOW() OR v_listing.status IN ('expired'::public.listing_status, 'cancelled'::public.listing_status) THEN
    RETURN json_build_object('success', false, 'error', 'This food listing has expired and is no longer safe to claim.');
  END IF;

  IF v_listing.pickup_window_start IS NOT NULL AND NOW() < v_listing.pickup_window_start THEN
    RETURN json_build_object('success', false, 'error', 'The pickup window has not opened yet.');
  END IF;
  IF v_listing.pickup_window_end IS NOT NULL AND NOW() > v_listing.pickup_window_end THEN
    RETURN json_build_object('success', false, 'error', 'The pickup window has already closed.');
  END IF;

  SELECT * INTO v_task
  FROM public.volunteer_tasks
  WHERE request_id = p_request_id
  ORDER BY id
  LIMIT 1
  FOR UPDATE;

  IF FOUND THEN
    IF v_task.status <> 'open'::public.volunteer_status THEN
      RETURN json_build_object('success', false, 'error', 'This task was already claimed by another volunteer.');
    END IF;

    UPDATE public.volunteer_tasks
    SET status       = 'assigned'::public.volunteer_status,
        volunteer_id = p_volunteer_id,
        updated_at   = NOW()
    WHERE id = v_task.id;
  ELSE
    INSERT INTO public.volunteer_tasks (request_id, volunteer_id, status, created_at, updated_at)
    VALUES (p_request_id, p_volunteer_id, 'assigned'::public.volunteer_status, NOW(), NOW())
    RETURNING id INTO v_new_task_id;
  END IF;

  UPDATE public.food_requests
  SET status     = 'assigned'::public.request_status,
      updated_at = NOW()
  WHERE id = p_request_id;

  RETURN json_build_object('success', true);
EXCEPTION WHEN OTHERS THEN
  RETURN json_build_object('success', false, 'error', 'Database error: ' || SQLERRM);
END;
$$;

CREATE OR REPLACE FUNCTION public.handle_task_assignment(
  p_task_id UUID,
  p_volunteer_id UUID,
  p_action TEXT
)
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_meta RECORD;
  v_vol RECORD;
  v_listing public.food_listings%ROWTYPE;
  v_request public.food_requests%ROWTYPE;
  v_task public.volunteer_tasks%ROWTYPE;
BEGIN
  IF auth.uid() IS DISTINCT FROM p_volunteer_id THEN
    RETURN json_build_object('success', false, 'error', 'Identity mismatch: you can only accept/decline your own tasks.');
  END IF;

  SELECT id, role, verification_status, deletion_requested_at
  INTO v_vol
  FROM public.profiles
  WHERE id = p_volunteer_id
  FOR UPDATE;

  IF NOT FOUND OR v_vol.role IS DISTINCT FROM 'volunteer'::public.user_role OR v_vol.verification_status IS DISTINCT FROM 'approved' THEN
    RETURN json_build_object('success', false, 'error', 'Unauthorized: Only KYC-approved volunteers can handle task assignments.');
  END IF;

  SELECT vt.id AS task_id, vt.request_id, fr.listing_id
  INTO v_meta
  FROM public.volunteer_tasks vt
  JOIN public.food_requests fr ON fr.id = vt.request_id
  WHERE vt.id = p_task_id;

  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'Task not found or already processed.');
  END IF;

  SELECT * INTO v_listing FROM public.food_listings WHERE id = v_meta.listing_id FOR UPDATE;
  SELECT * INTO v_request FROM public.food_requests WHERE id = v_meta.request_id FOR UPDATE;
  SELECT * INTO v_task
  FROM public.volunteer_tasks
  WHERE id = p_task_id AND volunteer_id = p_volunteer_id AND status = 'pending_acceptance'::public.volunteer_status
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'Task not found or already processed.');
  END IF;

  IF p_action = 'accept' THEN
    IF v_vol.deletion_requested_at IS NOT NULL THEN
      RETURN json_build_object('success', false, 'error', 'Cannot accept tasks while account deletion is in progress.');
    END IF;
    IF NOT public.is_listing_reactivable(v_listing) THEN
      -- Reconcile expired/closed listing cleanly rather than accepting unsafe food
      UPDATE public.food_listings SET status = 'expired'::public.listing_status, updated_at = NOW() WHERE id = v_listing.id AND status IN ('active', 'reserved');
      UPDATE public.volunteer_tasks SET status = 'cancelled'::public.volunteer_status, cancellation_reason = 'Listing expired before acceptance', cancelled_at = NOW(), updated_at = NOW() WHERE id = p_task_id;
      UPDATE public.food_requests SET status = 'cancelled'::public.request_status, updated_at = NOW() WHERE id = v_request.id;
      RETURN json_build_object('success', false, 'error', 'Food listing expired or pickup window closed before task acceptance.');
    END IF;

    UPDATE public.volunteer_tasks SET status = 'assigned'::public.volunteer_status, updated_at = NOW() WHERE id = p_task_id;
    RETURN json_build_object('success', true);

  ELSIF p_action = 'decline' THEN
    DELETE FROM public.volunteer_tasks WHERE id = p_task_id;

    IF public.is_listing_reactivable(v_listing) THEN
      UPDATE public.food_requests
      SET status = 'pending'::public.request_status, updated_at = NOW()
      WHERE id = v_task.request_id;

      IF NOT EXISTS (
        SELECT 1 FROM public.volunteer_tasks
        WHERE request_id = v_task.request_id
          AND status = 'open'::public.volunteer_status
      ) THEN
        INSERT INTO public.volunteer_tasks (request_id, volunteer_id, status, created_at, updated_at)
        VALUES (v_task.request_id, NULL, 'open'::public.volunteer_status, NOW(), NOW());
      END IF;
    ELSE
      UPDATE public.food_listings
      SET status = 'expired'::public.listing_status, updated_at = NOW()
      WHERE id = v_listing.id AND status IN ('active'::public.listing_status, 'reserved'::public.listing_status);

      UPDATE public.food_requests
      SET status = 'cancelled'::public.request_status, updated_at = NOW()
      WHERE id = v_task.request_id;
    END IF;

    RETURN json_build_object('success', true);
  ELSE
    RETURN json_build_object('success', false, 'error', 'Invalid action');
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.generate_qr_token(
  p_task_id UUID,
  p_type TEXT
)
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_token TEXT;
  v_expires_at TIMESTAMPTZ;
  v_meta RECORD;
  v_task public.volunteer_tasks%ROWTYPE;
  v_request public.food_requests%ROWTYPE;
  v_listing public.food_listings%ROWTYPE;
  v_caller_id UUID := auth.uid();
  v_is_admin BOOLEAN := FALSE;
BEGIN
  IF p_type IS NULL OR p_type NOT IN ('pickup', 'delivery') THEN
    RETURN json_build_object('success', false, 'error', 'Invalid type. Use pickup or delivery.');
  END IF;

  IF v_caller_id IS NULL THEN
    RETURN json_build_object('success', false, 'error', 'Unauthorized.');
  END IF;

  v_is_admin := public.has_permission(v_caller_id, 'users.read');

  SELECT vt.id AS task_id, vt.request_id, fr.listing_id
  INTO v_meta
  FROM public.volunteer_tasks vt
  JOIN public.food_requests fr ON fr.id = vt.request_id
  WHERE vt.id = p_task_id;

  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'Task not found.');
  END IF;

  SELECT * INTO v_listing FROM public.food_listings WHERE id = v_meta.listing_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'Associated food listing not found.');
  END IF;
  SELECT * INTO v_request FROM public.food_requests WHERE id = v_meta.request_id FOR UPDATE;
  SELECT * INTO v_task FROM public.volunteer_tasks WHERE id = p_task_id FOR UPDATE;

  IF p_type = 'pickup' THEN
    IF v_caller_id IS DISTINCT FROM v_listing.donor_id AND NOT v_is_admin THEN
      RETURN json_build_object('success', false, 'error', 'Unauthorized: only the listing donor can generate the pickup QR.');
    END IF;

    IF v_task.status <> 'assigned'::public.volunteer_status THEN
      RETURN json_build_object('success', false, 'error', 'Pickup QR can only be generated when task is assigned.');
    END IF;

    IF v_listing.status IN ('expired'::public.listing_status, 'cancelled'::public.listing_status, 'completed'::public.listing_status) THEN
      RETURN json_build_object(
        'success', false,
        'code', CASE WHEN v_listing.status = 'expired'::public.listing_status THEN 'FOOD_EXPIRED' ELSE 'LISTING_UNAVAILABLE' END,
        'error', 'Cannot generate pickup QR: food listing is ' || v_listing.status::text || '.'
      );
    END IF;

    IF v_listing.expiry_time IS NOT NULL AND v_listing.expiry_time <= NOW() THEN
      RETURN json_build_object(
        'success', false,
        'code', 'FOOD_EXPIRED',
        'unsafe_handoff_required', true,
        'error', 'Cannot generate pickup QR: food listing has passed its safety expiry time.'
      );
    END IF;

    IF v_listing.pickup_window_start IS NOT NULL AND NOW() < v_listing.pickup_window_start THEN
      RETURN json_build_object(
        'success', false,
        'code', 'PICKUP_WINDOW_NOT_OPEN',
        'error', 'Cannot generate pickup QR: the pickup window has not opened yet.'
      );
    END IF;

    IF v_listing.pickup_window_end IS NOT NULL AND NOW() > v_listing.pickup_window_end THEN
      RETURN json_build_object(
        'success', false,
        'code', 'PICKUP_WINDOW_CLOSED',
        'unsafe_handoff_required', true,
        'error', 'Cannot generate pickup QR: the pickup window has already closed.'
      );
    END IF;

  ELSIF p_type = 'delivery' THEN
    IF v_caller_id IS DISTINCT FROM v_request.receiver_id AND NOT v_is_admin THEN
      RETURN json_build_object('success', false, 'error', 'Unauthorized: only the request receiver can generate the delivery QR.');
    END IF;

    IF v_task.status <> 'picked_up'::public.volunteer_status THEN
      RETURN json_build_object('success', false, 'error', 'Delivery QR can only be generated after food is picked up.');
    END IF;

    IF v_listing.status IN ('expired'::public.listing_status, 'cancelled'::public.listing_status)
       OR (v_listing.expiry_time IS NOT NULL AND v_listing.expiry_time <= NOW()) THEN
      RETURN json_build_object(
        'success', false,
        'code', 'FOOD_EXPIRED_IN_TRANSIT',
        'unsafe_handoff_required', true,
        'error', 'Cannot generate delivery QR: food has passed its safety expiry time in transit and must be discarded safely.'
      );
    END IF;
  END IF;

  v_token := gen_random_uuid()::TEXT;
  v_expires_at := NOW() + INTERVAL '10 minutes';

  IF p_type = 'pickup' THEN
    UPDATE public.volunteer_tasks
    SET pickup_qr_token = v_token,
        pickup_qr_expires_at = v_expires_at,
        pickup_qr_used = false,
        updated_at = NOW()
    WHERE id = p_task_id;
  ELSE
    UPDATE public.volunteer_tasks
    SET delivery_qr_token = v_token,
        delivery_qr_expires_at = v_expires_at,
        delivery_qr_used = false,
        updated_at = NOW()
    WHERE id = p_task_id;
  END IF;

  RETURN json_build_object(
    'success', true,
    'token', v_token,
    'expires_at', v_expires_at
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.verify_qr_token(
  p_token TEXT,
  p_volunteer_id UUID
)
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_meta RECORD;
  v_task public.volunteer_tasks%ROWTYPE;
  v_request public.food_requests%ROWTYPE;
  v_listing public.food_listings%ROWTYPE;
  v_attempt public.qr_verification_attempts%ROWTYPE;
  v_type TEXT;
  v_volunteer_status TEXT;
  v_retry_after INT;
  v_fail_error TEXT;
BEGIN
  IF p_token IS NULL OR length(btrim(p_token)) = 0 THEN
    RETURN json_build_object('success', false, 'error', 'QR token is required.');
  END IF;

  IF auth.uid() IS DISTINCT FROM p_volunteer_id THEN
    RETURN json_build_object('success', false, 'error', 'Identity mismatch: you can only verify QR codes as yourself.');
  END IF;

  SELECT verification_status INTO v_volunteer_status
  FROM public.profiles
  WHERE id = auth.uid() AND role = 'volunteer'::public.user_role AND deletion_requested_at IS NULL;

  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'Unauthorized: only active registered volunteers can verify QR codes.');
  END IF;

  IF v_volunteer_status IS DISTINCT FROM 'approved' THEN
    RETURN json_build_object('success', false, 'error', 'Volunteer identity verification required before verifying tasks.');
  END IF;

  INSERT INTO public.qr_verification_attempts (user_id, window_start, failures, blocked_until)
  VALUES (p_volunteer_id, NOW(), 0, NULL)
  ON CONFLICT (user_id) DO NOTHING;

  SELECT * INTO v_attempt
  FROM public.qr_verification_attempts
  WHERE user_id = p_volunteer_id
  FOR UPDATE;

  IF v_attempt.blocked_until IS NOT NULL AND v_attempt.blocked_until > NOW() THEN
    v_retry_after := GREATEST(1, CEIL(EXTRACT(EPOCH FROM (v_attempt.blocked_until - NOW())))::INT);
    RETURN json_build_object(
      'success', false,
      'code', 'RATE_LIMITED',
      'retry_after', v_retry_after,
      'error', 'Too many failed attempts. Please wait 60 seconds.'
    );
  END IF;

  -- Lookup task/request/listing unlocked first, then lock in canonical order (BUG-13)
  SELECT vt.id AS task_id, vt.request_id, fr.listing_id, 'pickup'::text AS qr_type
  INTO v_meta
  FROM public.volunteer_tasks vt
  JOIN public.food_requests fr ON fr.id = vt.request_id
  WHERE vt.pickup_qr_token = p_token;

  IF NOT FOUND THEN
    SELECT vt.id AS task_id, vt.request_id, fr.listing_id, 'delivery'::text AS qr_type
    INTO v_meta
    FROM public.volunteer_tasks vt
    JOIN public.food_requests fr ON fr.id = vt.request_id
    WHERE vt.delivery_qr_token = p_token;
  END IF;

  IF NOT FOUND THEN
    UPDATE public.qr_verification_attempts
    SET
      window_start = CASE WHEN window_start <= NOW() - INTERVAL '60 seconds' THEN NOW() ELSE window_start END,
      failures = CASE WHEN window_start <= NOW() - INTERVAL '60 seconds' THEN 1 ELSE failures + 1 END,
      blocked_until = CASE
        WHEN (CASE WHEN window_start <= NOW() - INTERVAL '60 seconds' THEN 1 ELSE failures + 1 END) >= 5
        THEN NOW() + INTERVAL '60 seconds'
        ELSE NULL
      END
    WHERE user_id = p_volunteer_id;

    RETURN json_build_object('success', false, 'error', 'Invalid or unknown QR code.');
  END IF;

  v_type := v_meta.qr_type;

  -- Canonical locks: profiles -> food_listings -> food_requests -> volunteer_tasks
  SELECT * INTO v_listing FROM public.food_listings WHERE id = v_meta.listing_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'Associated food listing not found.');
  END IF;
  SELECT * INTO v_request FROM public.food_requests WHERE id = v_meta.request_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'Associated food request not found.');
  END IF;
  SELECT * INTO v_task FROM public.volunteer_tasks WHERE id = v_meta.task_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'Task not found.');
  END IF;

  IF v_task.volunteer_id IS DISTINCT FROM p_volunteer_id THEN
    UPDATE public.qr_verification_attempts
    SET
      window_start = CASE WHEN window_start <= NOW() - INTERVAL '60 seconds' THEN NOW() ELSE window_start END,
      failures = CASE WHEN window_start <= NOW() - INTERVAL '60 seconds' THEN 1 ELSE failures + 1 END,
      blocked_until = CASE
        WHEN (CASE WHEN window_start <= NOW() - INTERVAL '60 seconds' THEN 1 ELSE failures + 1 END) >= 5
        THEN NOW() + INTERVAL '60 seconds'
        ELSE NULL
      END
    WHERE user_id = p_volunteer_id;

    RETURN json_build_object('success', false, 'error', 'Unauthorized: you are not assigned to this task.');
  END IF;

  IF v_type = 'pickup' THEN
    IF COALESCE(v_task.pickup_qr_used, false) THEN
      v_fail_error := 'This QR code has already been used.';
    ELSIF v_task.pickup_qr_expires_at IS NULL OR v_task.pickup_qr_expires_at < NOW() THEN
      v_fail_error := 'QR code has expired. Please ask for a new one.';
    ELSIF v_task.status <> 'assigned'::public.volunteer_status THEN
      v_fail_error := 'Task is not in the correct state for pickup verification.';
    END IF;

    IF v_fail_error IS NOT NULL THEN
      UPDATE public.qr_verification_attempts
      SET
        window_start = CASE WHEN window_start <= NOW() - INTERVAL '60 seconds' THEN NOW() ELSE window_start END,
        failures = CASE WHEN window_start <= NOW() - INTERVAL '60 seconds' THEN 1 ELSE failures + 1 END,
        blocked_until = CASE
          WHEN (CASE WHEN window_start <= NOW() - INTERVAL '60 seconds' THEN 1 ELSE failures + 1 END) >= 5
          THEN NOW() + INTERVAL '60 seconds'
          ELSE NULL
        END
      WHERE user_id = p_volunteer_id;

      RETURN json_build_object('success', false, 'error', v_fail_error);
    END IF;

    -- Block new pickup if donor or receiver has an account deletion in progress (BUG-03)
    IF EXISTS (
      SELECT 1 FROM public.profiles
      WHERE id IN (v_listing.donor_id, v_request.receiver_id)
        AND deletion_requested_at IS NOT NULL
    ) THEN
      RETURN json_build_object(
        'success', false,
        'code', 'ACCOUNT_DELETION_IN_PROGRESS',
        'error', 'Pickup blocked because a participant account is closing.'
      );
    END IF;

    IF v_request.status IN ('cancelled'::public.request_status, 'rejected'::public.request_status, 'delivered'::public.request_status, 'completed'::public.request_status) THEN
      RETURN json_build_object(
        'success', false,
        'code', 'REQUEST_UNAVAILABLE',
        'error', 'Pickup blocked: food request is ' || v_request.status::text || '.'
      );
    END IF;

    IF v_listing.status IN ('expired'::public.listing_status, 'cancelled'::public.listing_status, 'completed'::public.listing_status) THEN
      RETURN json_build_object(
        'success', false,
        'code', CASE WHEN v_listing.status = 'expired'::public.listing_status THEN 'FOOD_EXPIRED' ELSE 'LISTING_UNAVAILABLE' END,
        'error', 'Pickup blocked: food listing is ' || v_listing.status::text || '.'
      );
    END IF;

    IF v_listing.expiry_time IS NOT NULL AND v_listing.expiry_time <= NOW() THEN
      UPDATE public.food_listings SET status = 'expired'::public.listing_status, updated_at = NOW() WHERE id = v_listing.id;

      UPDATE public.volunteer_tasks
      SET status = 'cancelled'::public.volunteer_status,
          cancellation_reason = 'UNSAFE_HANDOFF (food_expired_before_pickup): Food listing passed safety expiry prior to pickup',
          cancelled_at = NOW(),
          unsafe_handoff_at = NOW(),
          unsafe_handoff_reason = 'food_expired_before_pickup',
          pickup_qr_token = NULL, delivery_qr_token = NULL,
          pickup_qr_used = true, delivery_qr_used = true,
          pickup_qr_expires_at = NOW(), delivery_qr_expires_at = NOW(),
          updated_at = NOW()
      WHERE id IN (
        SELECT id FROM public.volunteer_tasks
        WHERE id = v_task.id
           OR (request_id = v_request.id AND status NOT IN ('cancelled'::public.volunteer_status, 'delivered'::public.volunteer_status, 'completed'::public.volunteer_status))
        ORDER BY id
      );

      UPDATE public.food_requests SET status = 'cancelled'::public.request_status, updated_at = NOW() WHERE id = v_request.id;

      INSERT INTO public.notifications (user_id, title, message, type, link)
      VALUES
        (v_listing.donor_id, 'Pickup Blocked — Food Expired', 'Pickup for "' || COALESCE(v_listing.title, 'Food Listing') || '" was blocked because the safety expiry time passed.', 'status_update', '/listings'),
        (v_request.receiver_id, 'Pickup Cancelled — Food Expired', 'Delivery for "' || COALESCE(v_listing.title, 'Food Listing') || '" was cancelled at pickup because the food passed its safety expiry time.', 'status_update', '/requests');

      RETURN json_build_object(
        'success', false,
        'code', 'FOOD_EXPIRED',
        'unsafe_handoff_required', false,
        'task_id', v_task.id,
        'error', 'Pickup blocked: food has passed its safety expiry time and cannot be distributed.'
      );
    END IF;

    IF v_listing.pickup_window_start IS NOT NULL AND NOW() < v_listing.pickup_window_start THEN
      RETURN json_build_object('success', false, 'code', 'PICKUP_WINDOW_NOT_OPEN', 'unsafe_handoff_required', false, 'task_id', v_task.id, 'error', 'Pickup blocked: the scheduled pickup window has not opened yet.');
    END IF;

    IF v_listing.pickup_window_end IS NOT NULL AND NOW() > v_listing.pickup_window_end THEN
      RETURN json_build_object('success', false, 'code', 'PICKUP_WINDOW_CLOSED', 'unsafe_handoff_required', false, 'task_id', v_task.id, 'error', 'Pickup blocked: the scheduled pickup window has closed.');
    END IF;

    UPDATE public.volunteer_tasks
    SET status = 'picked_up'::public.volunteer_status,
        pickup_qr_used = true,
        pickup_verified_at = NOW(),
        picked_up_at = NOW(),
        updated_at = NOW()
    WHERE id = v_task.id;

    UPDATE public.food_requests
    SET status = 'picked_up'::public.request_status, updated_at = NOW()
    WHERE id = v_task.request_id;

  ELSE
    IF COALESCE(v_task.delivery_qr_used, false) THEN
      v_fail_error := 'This QR code has already been used.';
    ELSIF v_task.delivery_qr_expires_at IS NULL OR v_task.delivery_qr_expires_at < NOW() THEN
      v_fail_error := 'QR code has expired. Please ask for a new one.';
    ELSIF v_task.status NOT IN ('picked_up'::public.volunteer_status) THEN
      v_fail_error := 'Pickup must be completed before delivery verification.';
    END IF;

    IF v_fail_error IS NOT NULL THEN
      UPDATE public.qr_verification_attempts
      SET
        window_start = CASE WHEN window_start <= NOW() - INTERVAL '60 seconds' THEN NOW() ELSE window_start END,
        failures = CASE WHEN window_start <= NOW() - INTERVAL '60 seconds' THEN 1 ELSE failures + 1 END,
        blocked_until = CASE
          WHEN (CASE WHEN window_start <= NOW() - INTERVAL '60 seconds' THEN 1 ELSE failures + 1 END) >= 5
          THEN NOW() + INTERVAL '60 seconds'
          ELSE NULL
        END
      WHERE user_id = p_volunteer_id;

      RETURN json_build_object('success', false, 'error', v_fail_error);
    END IF;

    IF v_listing.status IN ('expired'::public.listing_status, 'cancelled'::public.listing_status)
       OR (v_listing.expiry_time IS NOT NULL AND v_listing.expiry_time <= NOW()) THEN
      IF v_listing.status <> 'cancelled'::public.listing_status THEN
        UPDATE public.food_listings SET status = 'expired'::public.listing_status, updated_at = NOW() WHERE id = v_listing.id;
      END IF;

      UPDATE public.volunteer_tasks
      SET delivery_qr_token = NULL, delivery_qr_used = true, delivery_qr_expires_at = NOW(), updated_at = NOW()
      WHERE id = v_task.id;

      RETURN json_build_object(
        'success', false,
        'code', 'FOOD_EXPIRED_IN_TRANSIT',
        'unsafe_handoff_required', true,
        'task_id', v_task.id,
        'error', 'Delivery blocked: food expired during transit and must not be handed off. Report unsafe/expired food to close this task.'
      );
    END IF;

    UPDATE public.volunteer_tasks
    SET status = 'delivered'::public.volunteer_status,
        delivery_qr_used = true,
        delivery_verified_at = NOW(),
        delivered_at = NOW(),
        completed_at = NOW(),
        updated_at = NOW()
    WHERE id = v_task.id;

    UPDATE public.food_requests SET status = 'delivered'::public.request_status, updated_at = NOW() WHERE id = v_task.request_id;
    UPDATE public.food_listings SET status = 'completed'::public.listing_status, updated_at = NOW() WHERE id = v_listing.id;
  END IF;

  UPDATE public.qr_verification_attempts
  SET window_start = NOW(), failures = 0, blocked_until = NULL
  WHERE user_id = p_volunteer_id;

  RETURN json_build_object(
    'success', true,
    'new_status', CASE WHEN v_type = 'pickup' THEN 'picked_up' ELSE 'delivered' END,
    'task_id', v_task.id,
    'type', v_type
  );
EXCEPTION WHEN OTHERS THEN
  RETURN json_build_object('success', false, 'error', 'Database error: ' || SQLERRM);
END;
$$;

CREATE OR REPLACE FUNCTION public.abort_volunteer_task(
  p_task_id UUID,
  p_volunteer_id UUID,
  p_reason TEXT
)
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_meta RECORD;
  v_task public.volunteer_tasks%ROWTYPE;
  v_request public.food_requests%ROWTYPE;
  v_listing public.food_listings%ROWTYPE;
  v_volunteer_name TEXT;
  v_other_requests_count INT;
  v_can_reactivate BOOLEAN;
BEGIN
  IF p_reason IS NULL OR TRIM(p_reason) = '' THEN
    RETURN json_build_object('success', false, 'error', 'Cancellation reason is required.');
  END IF;

  IF auth.uid() IS DISTINCT FROM p_volunteer_id THEN
    RETURN json_build_object('success', false, 'error', 'Identity mismatch: you can only abort your own tasks.');
  END IF;

  SELECT vt.id AS task_id, vt.request_id, fr.listing_id
  INTO v_meta
  FROM public.volunteer_tasks vt
  JOIN public.food_requests fr ON fr.id = vt.request_id
  WHERE vt.id = p_task_id;

  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'Task not found or you are not authorized to abort it.');
  END IF;

  -- Canonical locks: food_listings -> food_requests -> volunteer_tasks
  SELECT * INTO v_listing FROM public.food_listings WHERE id = v_meta.listing_id FOR UPDATE;
  SELECT * INTO v_request FROM public.food_requests WHERE id = v_meta.request_id FOR UPDATE;
  SELECT * INTO v_task FROM public.volunteer_tasks WHERE id = p_task_id AND volunteer_id = p_volunteer_id FOR UPDATE;

  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'Task not found or you are not authorized to abort it.');
  END IF;

  IF v_task.status IN ('picked_up'::public.volunteer_status, 'delivered'::public.volunteer_status, 'completed'::public.volunteer_status) THEN
    RETURN json_build_object('success', false, 'error', 'Cannot abort task after food has been picked up. Report unsafe/expired food or contact support.');
  END IF;

  IF v_task.status = 'cancelled'::public.volunteer_status THEN
    RETURN json_build_object('success', true, 'message', 'Task was already cancelled.');
  END IF;

  SELECT full_name INTO v_volunteer_name FROM public.profiles WHERE id = p_volunteer_id;
  v_can_reactivate := v_listing.id IS NOT NULL AND public.is_listing_reactivable(v_listing);

  UPDATE public.volunteer_tasks
  SET status = 'cancelled'::public.volunteer_status,
      cancellation_reason = p_reason,
      cancelled_at = NOW(),
      pickup_qr_token = NULL, delivery_qr_token = NULL,
      pickup_qr_used = TRUE, delivery_qr_used = TRUE,
      pickup_qr_expires_at = NOW(), delivery_qr_expires_at = NOW(),
      updated_at = NOW()
  WHERE id = p_task_id;

  IF v_can_reactivate THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.volunteer_tasks vt
      WHERE vt.request_id = v_task.request_id
        AND vt.status NOT IN ('cancelled'::public.volunteer_status, 'completed'::public.volunteer_status, 'delivered'::public.volunteer_status)
        AND vt.id <> p_task_id
    ) THEN
      UPDATE public.food_requests SET status = 'pending'::public.request_status, updated_at = NOW() WHERE id = v_task.request_id;

      IF NOT EXISTS (
        SELECT 1 FROM public.volunteer_tasks
        WHERE request_id = v_task.request_id AND status = 'open'::public.volunteer_status
      ) THEN
        INSERT INTO public.volunteer_tasks (request_id, volunteer_id, status, created_at, updated_at)
        VALUES (v_task.request_id, NULL, 'open'::public.volunteer_status, NOW(), NOW());
      END IF;
    END IF;
  ELSE
    IF v_listing.id IS NOT NULL AND v_listing.status IN ('active'::public.listing_status, 'reserved'::public.listing_status) THEN
      UPDATE public.food_listings SET status = 'expired'::public.listing_status, updated_at = NOW() WHERE id = v_listing.id;
    END IF;
    UPDATE public.food_requests SET status = 'cancelled'::public.request_status, updated_at = NOW() WHERE id = v_task.request_id;
  END IF;

  IF v_listing.id IS NOT NULL THEN
    SELECT COUNT(*) INTO v_other_requests_count
    FROM public.food_requests
    WHERE listing_id = v_request.listing_id
      AND status NOT IN ('cancelled'::public.request_status, 'rejected'::public.request_status, 'delivered'::public.request_status, 'completed'::public.request_status)
      AND id <> v_task.request_id;

    IF v_other_requests_count = 0 AND v_listing.status = 'reserved'::public.listing_status AND NOT v_can_reactivate THEN
      UPDATE public.food_listings
      SET status = 'expired'::public.listing_status, updated_at = NOW()
      WHERE id = v_request.listing_id;
    END IF;

    INSERT INTO public.notifications (user_id, title, message, type, link)
    VALUES
      (
        v_listing.donor_id,
        'Volunteer Aborted Task',
        'The assigned volunteer (' || COALESCE(v_volunteer_name, 'Unknown') || ') cancelled pickup for ' || COALESCE(v_listing.title, 'Food Listing') || '. Reason: ' || p_reason ||
        CASE WHEN v_can_reactivate THEN '. Returning to open dispatch.' ELSE '. The listing expired or pickup window closed.' END,
        'status_update',
        '/dashboard'
      ),
      (
        v_request.receiver_id,
        'Delivery Cancelled',
        'The assigned volunteer (' || COALESCE(v_volunteer_name, 'Unknown') || ') cancelled delivery for ' || COALESCE(v_listing.title, 'Food Listing') || '. Reason: ' || p_reason ||
        CASE WHEN v_can_reactivate THEN '. Returning to volunteer pool.' ELSE '. Food is no longer within its safe pickup window.' END,
        'status_update',
        '/requests'
      );
  END IF;

  RETURN json_build_object('success', true);
EXCEPTION WHEN OTHERS THEN
  RETURN json_build_object('success', false, 'error', 'Database error: ' || SQLERRM);
END;
$$;

CREATE OR REPLACE FUNCTION public.cancel_food_request(p_request_id UUID)
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_listing_id UUID;
  v_listing public.food_listings%ROWTYPE;
  v_request public.food_requests%ROWTYPE;
  v_other_requests_count INT;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN json_build_object('success', false, 'error', 'Unauthorized.');
  END IF;

  SELECT listing_id INTO v_listing_id FROM public.food_requests WHERE id = p_request_id;
  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'Request not found.');
  END IF;

  -- Canonical locks: food_listings -> food_requests -> volunteer_tasks (BUG-13)
  SELECT * INTO v_listing FROM public.food_listings WHERE id = v_listing_id FOR UPDATE;
  SELECT * INTO v_request FROM public.food_requests WHERE id = p_request_id FOR UPDATE;

  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'Request not found.');
  END IF;

  IF v_request.receiver_id <> auth.uid() AND NOT public.has_permission(auth.uid(), 'users.read') THEN
    RETURN json_build_object('success', false, 'error', 'Forbidden: you can only cancel your own food requests.');
  END IF;

  IF v_request.status <> 'pending'::public.request_status THEN
    RETURN json_build_object('success', false, 'error', 'Cannot cancel request: request is already ' || v_request.status::text || '.');
  END IF;

  UPDATE public.food_requests
  SET status = 'cancelled'::public.request_status, updated_at = NOW()
  WHERE id = p_request_id;

  UPDATE public.volunteer_tasks
  SET status = 'cancelled'::public.volunteer_status, updated_at = NOW()
  WHERE id IN (
    SELECT id FROM public.volunteer_tasks
    WHERE request_id = p_request_id
      AND status IN ('open'::public.volunteer_status, 'pending_acceptance'::public.volunteer_status)
    ORDER BY id
    FOR UPDATE
  );

  IF v_listing.id IS NOT NULL THEN
    SELECT COUNT(*) INTO v_other_requests_count
    FROM public.food_requests
    WHERE listing_id = v_request.listing_id
      AND status NOT IN ('cancelled'::public.request_status, 'rejected'::public.request_status, 'delivered'::public.request_status, 'completed'::public.request_status)
      AND id <> p_request_id;

    IF v_other_requests_count = 0 AND v_listing.status = 'reserved'::public.listing_status THEN
      UPDATE public.food_listings
      SET status = CASE
            WHEN public.is_listing_reactivable(v_listing)
            THEN 'active'::public.listing_status
            ELSE 'expired'::public.listing_status
          END,
          updated_at = NOW()
      WHERE id = v_listing.id;
    END IF;
  END IF;

  RETURN json_build_object('success', true);
EXCEPTION WHEN OTHERS THEN
  RETURN json_build_object('success', false, 'error', SQLERRM);
END;
$$;

-- Reconcile stale pending assignments AND expired active/assigned food listings (BUG-05 / BUG-12 / BUG-13)
CREATE OR REPLACE FUNCTION public.reconcile_expired_food_lifecycle()
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_rec RECORD;
  v_req RECORD;
  v_task RECORD;
  v_prepickup_closed INT := 0;
  v_in_transit_flagged INT := 0;
  v_listings_expired INT := 0;
BEGIN
  -- Lock order: food_listings -> food_requests -> volunteer_tasks
  FOR v_rec IN
    SELECT *
    FROM public.food_listings
    WHERE status IN ('active'::public.listing_status, 'reserved'::public.listing_status)
      AND (
        (expiry_time IS NOT NULL AND expiry_time <= NOW())
        OR (pickup_window_end IS NOT NULL AND pickup_window_end <= NOW())
      )
    ORDER BY id
    FOR UPDATE SKIP LOCKED
  LOOP
    -- Lock child requests first
    FOR v_req IN
      SELECT *
      FROM public.food_requests
      WHERE listing_id = v_rec.id
      ORDER BY id
      FOR UPDATE
    LOOP
      -- Check if any task is already picked_up in transit
      SELECT * INTO v_task
      FROM public.volunteer_tasks
      WHERE request_id = v_req.id
        AND status = 'picked_up'::public.volunteer_status
      ORDER BY id
      LIMIT 1
      FOR UPDATE;

      IF FOUND THEN
        -- Burn delivery QR token if expired in transit, mark listing expired, and alert volunteer
        IF v_rec.expiry_time IS NOT NULL AND v_rec.expiry_time <= NOW() THEN
          UPDATE public.volunteer_tasks
          SET delivery_qr_token = NULL,
              delivery_qr_used = true,
              delivery_qr_expires_at = NOW(),
              updated_at = NOW()
          WHERE id = v_task.id
            AND delivery_qr_token IS NOT NULL;

          IF FOUND THEN
            INSERT INTO public.notifications (user_id, title, message, type, link)
            VALUES (
              v_task.volunteer_id,
              'Urgent Food Safety Alert — Expired In Transit',
              '"' || COALESCE(v_rec.title, 'Food Listing') || '" has passed its safety expiry time during transport. Quarantine food and submit safe disposal in Volunteer Tasks.',
              'safety_alert',
              '/tasks'
            );
            v_in_transit_flagged := v_in_transit_flagged + 1;
          END IF;
        END IF;
        CONTINUE;
      END IF;

      -- Close stuck pre-pickup tasks (open / pending_acceptance / assigned) so they never stay trapped
      UPDATE public.volunteer_tasks
      SET status = 'cancelled'::public.volunteer_status,
          cancellation_reason = 'FOOD_LIFECYCLE_EXPIRED: Listing expiry or pickup window passed before pickup.',
          cancelled_at = NOW(),
          pickup_qr_token = NULL, delivery_qr_token = NULL,
          pickup_qr_used = true, delivery_qr_used = true,
          pickup_qr_expires_at = NOW(), delivery_qr_expires_at = NOW(),
          updated_at = NOW()
      WHERE id IN (
        SELECT id FROM public.volunteer_tasks
        WHERE request_id = v_req.id
          AND status IN ('open'::public.volunteer_status, 'pending_acceptance'::public.volunteer_status, 'assigned'::public.volunteer_status)
        ORDER BY id
        FOR UPDATE
      );

      IF FOUND THEN
        v_prepickup_closed := v_prepickup_closed + 1;
      END IF;

      IF v_req.status IN ('pending'::public.request_status, 'assigned'::public.request_status) THEN
        UPDATE public.food_requests
        SET status = 'cancelled'::public.request_status, updated_at = NOW()
        WHERE id = v_req.id;
      END IF;
    END LOOP;

    -- Finally expire listing if truly past expiry_time, or if pickup_window_end passed with no active picked_up transit
    IF (v_rec.expiry_time IS NOT NULL AND v_rec.expiry_time <= NOW())
       OR NOT EXISTS (
         SELECT 1
         FROM public.volunteer_tasks vt
         JOIN public.food_requests fr ON fr.id = vt.request_id
         WHERE fr.listing_id = v_rec.id
           AND vt.status = 'picked_up'::public.volunteer_status
       ) THEN
      UPDATE public.food_listings
      SET status = 'expired'::public.listing_status, updated_at = NOW()
      WHERE id = v_rec.id;
      v_listings_expired := v_listings_expired + 1;
    END IF;
  END LOOP;

  RETURN json_build_object(
    'success', true,
    'listings_expired', v_listings_expired,
    'prepickup_tasks_closed', v_prepickup_closed,
    'in_transit_flagged', v_in_transit_flagged
  );
EXCEPTION WHEN OTHERS THEN
  RETURN json_build_object('success', false, 'error', SQLERRM);
END;
$$;

REVOKE ALL ON FUNCTION public.reconcile_expired_food_lifecycle() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reconcile_expired_food_lifecycle() TO service_role;

CREATE OR REPLACE FUNCTION public.auto_expire_stale_tasks()
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_count INT := 0;
  v_cand RECORD;
  v_listing public.food_listings%ROWTYPE;
  v_reconcile JSON;
  v_reconciled BOOLEAN := false;
BEGIN
  -- 1. First reconcile any expired / past-window listings & assigned tasks (BUG-12)
  v_reconcile := public.reconcile_expired_food_lifecycle();
  v_reconciled := COALESCE((v_reconcile->>'success')::boolean, false);
  IF NOT v_reconciled THEN
    RETURN json_build_object('success', false, 'error', COALESCE(v_reconcile->>'error', 'Lifecycle reconciliation failed'));
  END IF;

  -- 2. Return unaccepted pending_acceptance tasks > 10m in canonical lock order
  FOR v_cand IN
    SELECT vt.id AS task_id, vt.request_id, fr.listing_id
    FROM public.volunteer_tasks vt
    JOIN public.food_requests fr ON fr.id = vt.request_id
    WHERE vt.status = 'pending_acceptance'::public.volunteer_status
      AND vt.created_at < NOW() - INTERVAL '10 minutes'
    ORDER BY fr.listing_id, vt.request_id, vt.id
  LOOP
    SELECT * INTO v_listing FROM public.food_listings WHERE id = v_cand.listing_id FOR UPDATE;
    PERFORM 1 FROM public.food_requests WHERE id = v_cand.request_id FOR UPDATE;
    PERFORM 1 FROM public.volunteer_tasks
    WHERE id = v_cand.task_id
      AND status = 'pending_acceptance'::public.volunteer_status
      AND created_at < NOW() - INTERVAL '10 minutes'
    FOR UPDATE;

    IF NOT FOUND THEN CONTINUE; END IF;

    DELETE FROM public.volunteer_tasks WHERE id = v_cand.task_id;

    IF v_listing.id IS NOT NULL AND public.is_listing_reactivable(v_listing) THEN
      UPDATE public.food_requests
      SET status = 'pending'::public.request_status, updated_at = NOW()
      WHERE id = v_cand.request_id;

      IF NOT EXISTS (
        SELECT 1 FROM public.volunteer_tasks
        WHERE request_id = v_cand.request_id AND status = 'open'::public.volunteer_status
      ) THEN
        INSERT INTO public.volunteer_tasks (request_id, volunteer_id, status, created_at, updated_at)
        VALUES (v_cand.request_id, NULL, 'open'::public.volunteer_status, NOW(), NOW());
      END IF;
    ELSE
      UPDATE public.food_requests
      SET status = 'cancelled'::public.request_status, updated_at = NOW()
      WHERE id = v_cand.request_id;
    END IF;

    v_count := v_count + 1;
  END LOOP;

  RETURN json_build_object(
    'success', true,
    'expired_count', v_count,
    'reconciliation', v_reconcile
  );
EXCEPTION WHEN OTHERS THEN
  RETURN json_build_object('success', false, 'error', SQLERRM);
END;
$$;

-- ─── 9. BUG-03 / BUG-04 / BUG-05: Resumable Idempotent Account Deletion Saga ─
CREATE TABLE IF NOT EXISTS public.account_deletion_jobs (
  user_id UUID PRIMARY KEY,
  user_ref_hash TEXT NOT NULL,
  stage TEXT NOT NULL CHECK (stage IN ('frozen', 'storage_cleaned', 'db_cleaned', 'completed')),
  identity_paths JSONB NOT NULL DEFAULT '[]'::jsonb,
  listing_urls JSONB NOT NULL DEFAULT '[]'::jsonb,
  last_error TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

ALTER TABLE public.account_deletion_jobs ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.account_deletion_jobs FROM PUBLIC, anon, authenticated;
GRANT ALL PRIVILEGES ON TABLE public.account_deletion_jobs TO service_role;

CREATE OR REPLACE FUNCTION public.begin_user_account_deletion(p_user_id UUID)
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_existing public.account_deletion_jobs%ROWTYPE;
  v_docs JSONB;
  v_identity_paths TEXT[] := ARRAY[]::TEXT[];
  v_listing_urls TEXT[] := ARRAY[]::TEXT[];
  v_has_active_picked_up BOOLEAN;
BEGIN
  IF p_user_id IS NULL THEN
    RETURN json_build_object('success', false, 'error', 'User ID is required.');
  END IF;

  -- Lock profile row first (BUG-13)
  SELECT documents INTO v_docs
  FROM public.profiles
  WHERE id = p_user_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'code', 'NOT_FOUND', 'error', 'Profile not found.');
  END IF;

  -- Idempotent resume if already cleaned Storage/DB on an interrupted previous call (BUG-04)
  SELECT * INTO v_existing
  FROM public.account_deletion_jobs
  WHERE user_id = p_user_id
  FOR UPDATE;

  IF FOUND AND v_existing.stage IN ('storage_cleaned', 'db_cleaned', 'completed') THEN
    RETURN json_build_object(
      'success', true,
      'stage', v_existing.stage,
      'identity_paths', v_existing.identity_paths,
      'listing_urls', v_existing.listing_urls
    );
  END IF;

  -- Lock candidate active listings/requests/tasks in canonical order before deciding (BUG-03 / BUG-13)
  PERFORM 1
  FROM public.food_listings fl
  WHERE fl.donor_id = p_user_id
     OR EXISTS (
       SELECT 1 FROM public.food_requests fr
       WHERE fr.listing_id = fl.id
         AND (
           fr.receiver_id = p_user_id
           OR EXISTS (SELECT 1 FROM public.volunteer_tasks vt WHERE vt.request_id = fr.id AND vt.volunteer_id = p_user_id)
         )
     )
  ORDER BY fl.id
  FOR UPDATE;

  SELECT EXISTS (
    SELECT 1
    FROM public.volunteer_tasks vt
    JOIN public.food_requests fr ON fr.id = vt.request_id
    JOIN public.food_listings fl ON fl.id = fr.listing_id
    WHERE vt.status = 'picked_up'::public.volunteer_status
      AND (
        vt.volunteer_id = p_user_id
        OR fr.receiver_id = p_user_id
        OR fl.donor_id = p_user_id
      )
  ) INTO v_has_active_picked_up;

  IF v_has_active_picked_up THEN
    RETURN json_build_object(
      'success', false,
      'code', 'ACTIVE_DELIVERY',
      'error', 'Resolve active picked-up deliveries (donor, receiver, or volunteer) before account deletion.'
    );
  END IF;

  -- Freeze the account against ANY new concurrent listings, requests, claims, or pickups (BUG-03)
  UPDATE public.profiles
  SET deletion_requested_at = COALESCE(deletion_requested_at, NOW()),
      updated_at = NOW()
  WHERE id = p_user_id;

  IF v_docs IS NOT NULL AND jsonb_typeof(v_docs) = 'object' THEN
    SELECT COALESCE(ARRAY_AGG(val), ARRAY[]::TEXT[])
    INTO v_identity_paths
    FROM (
      SELECT value #>> '{}' AS val
      FROM jsonb_each(v_docs)
      WHERE jsonb_typeof(value) = 'string'
    ) s
    WHERE val LIKE ('verification/' || p_user_id::text || '/%');
  END IF;

  SELECT COALESCE(ARRAY_AGG(image_url), ARRAY[]::TEXT[])
  INTO v_listing_urls
  FROM public.food_listings
  WHERE donor_id = p_user_id
    AND image_url IS NOT NULL;

  INSERT INTO public.account_deletion_jobs (
    user_id, user_ref_hash, stage, identity_paths, listing_urls, last_error, updated_at
  )
  VALUES (
    p_user_id,
    public.audit_user_ref_hash(p_user_id),
    'frozen',
    to_jsonb(v_identity_paths),
    to_jsonb(v_listing_urls),
    NULL,
    NOW()
  )
  ON CONFLICT (user_id) DO UPDATE
  SET stage          = 'frozen',
      identity_paths = EXCLUDED.identity_paths,
      listing_urls   = EXCLUDED.listing_urls,
      last_error     = NULL,
      updated_at     = NOW();

  RETURN json_build_object(
    'success', true,
    'stage', 'frozen',
    'identity_paths', to_json(v_identity_paths),
    'listing_urls', to_json(v_listing_urls)
  );
EXCEPTION WHEN OTHERS THEN
  RETURN json_build_object('success', false, 'error', 'Database error: ' || SQLERRM);
END;
$$;

REVOKE ALL ON FUNCTION public.begin_user_account_deletion(UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.begin_user_account_deletion(UUID) TO service_role;

CREATE OR REPLACE FUNCTION public.mark_account_deletion_stage(
  p_user_id UUID,
  p_stage TEXT,
  p_error TEXT DEFAULT NULL
)
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
BEGIN
  UPDATE public.account_deletion_jobs
  SET stage = p_stage,
      last_error = left(p_error, 500),
      updated_at = NOW()
  WHERE user_id = p_user_id;

  RETURN json_build_object('success', FOUND);
END;
$$;

REVOKE ALL ON FUNCTION public.mark_account_deletion_stage(UUID, TEXT, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mark_account_deletion_stage(UUID, TEXT, TEXT) TO service_role;

CREATE OR REPLACE FUNCTION public.cleanup_user_domain_data_for_deletion(p_user_id UUID)
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_job public.account_deletion_jobs%ROWTYPE;
  v_req RECORD;
  v_listing public.food_listings%ROWTYPE;
  v_other_reqs INT;
  v_can_reactivate BOOLEAN;
BEGIN
  IF p_user_id IS NULL THEN
    RETURN json_build_object('success', false, 'error', 'User ID is required.');
  END IF;

  SELECT * INTO v_job FROM public.account_deletion_jobs WHERE user_id = p_user_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'Deletion job not initialized.');
  END IF;

  IF v_job.stage IN ('db_cleaned', 'completed') THEN
    RETURN json_build_object('success', true, 'stage', v_job.stage, 'already_cleaned', true);
  END IF;

  IF v_job.stage <> 'storage_cleaned' THEN
    RETURN json_build_object('success', false, 'error', 'Storage cleanup must succeed before domain record deletion.');
  END IF;

  -- Re-check active deliveries across all 3 roles in canonical lock order
  PERFORM 1
  FROM public.food_listings fl
  WHERE fl.donor_id = p_user_id
     OR EXISTS (
       SELECT 1 FROM public.food_requests fr
       WHERE fr.listing_id = fl.id
         AND (
           fr.receiver_id = p_user_id
           OR EXISTS (SELECT 1 FROM public.volunteer_tasks vt WHERE vt.request_id = fr.id AND vt.volunteer_id = p_user_id)
         )
     )
  ORDER BY fl.id
  FOR UPDATE;

  IF EXISTS (
    SELECT 1
    FROM public.volunteer_tasks vt
    JOIN public.food_requests fr ON fr.id = vt.request_id
    JOIN public.food_listings fl ON fl.id = fr.listing_id
    WHERE vt.status = 'picked_up'::public.volunteer_status
      AND (vt.volunteer_id = p_user_id OR fr.receiver_id = p_user_id OR fl.donor_id = p_user_id)
  ) THEN
    RETURN json_build_object(
      'success', false,
      'code', 'ACTIVE_DELIVERY',
      'error', 'Resolve active picked-up deliveries before account deletion.'
    );
  END IF;

  -- 1. Release pending_acceptance / assigned tasks owned by volunteer ONLY IF listing is still reactivable (BUG-05)
  FOR v_req IN
    SELECT vt.id AS task_id, vt.request_id, fr.listing_id
    FROM public.volunteer_tasks vt
    JOIN public.food_requests fr ON fr.id = vt.request_id
    WHERE vt.volunteer_id = p_user_id
      AND vt.status IN ('pending_acceptance'::public.volunteer_status, 'assigned'::public.volunteer_status)
    ORDER BY fr.listing_id, vt.request_id, vt.id
    FOR UPDATE
  LOOP
    SELECT * INTO v_listing FROM public.food_listings WHERE id = v_req.listing_id FOR UPDATE;
    v_can_reactivate := v_listing.id IS NOT NULL AND public.is_listing_reactivable(v_listing);

    DELETE FROM public.volunteer_tasks WHERE id = v_req.task_id;

    IF v_can_reactivate THEN
      UPDATE public.food_requests
      SET status = 'pending'::public.request_status, updated_at = NOW()
      WHERE id = v_req.request_id
        AND status IN ('assigned'::public.request_status, 'pending'::public.request_status);

      IF NOT EXISTS (
        SELECT 1 FROM public.volunteer_tasks
        WHERE request_id = v_req.request_id AND status = 'open'::public.volunteer_status
      ) THEN
        INSERT INTO public.volunteer_tasks (request_id, volunteer_id, status, created_at, updated_at)
        VALUES (v_req.request_id, NULL, 'open'::public.volunteer_status, NOW(), NOW());
      END IF;
    ELSE
      UPDATE public.food_requests
      SET status = 'cancelled'::public.request_status, updated_at = NOW()
      WHERE id = v_req.request_id
        AND status IN ('assigned'::public.request_status, 'pending'::public.request_status);

      IF v_listing.id IS NOT NULL AND v_listing.status = 'reserved'::public.listing_status THEN
        UPDATE public.food_listings SET status = 'expired'::public.listing_status, updated_at = NOW() WHERE id = v_listing.id;
      END IF;
    END IF;
  END LOOP;

  -- Preserve historical/delivered/cancelled volunteer tasks by clearing personal FK only
  UPDATE public.volunteer_tasks
  SET volunteer_id = NULL, updated_at = NOW()
  WHERE volunteer_id = p_user_id;

  -- 2. Remove receiver requests & conditionally reactivate unreserved listings (checking expiry/window/unsafe!) (BUG-05)
  FOR v_req IN
    SELECT id, listing_id
    FROM public.food_requests
    WHERE receiver_id = p_user_id
    ORDER BY listing_id, id
    FOR UPDATE
  LOOP
    SELECT * INTO v_listing FROM public.food_listings WHERE id = v_req.listing_id FOR UPDATE;
    DELETE FROM public.volunteer_tasks WHERE request_id = v_req.id;
    DELETE FROM public.food_requests WHERE id = v_req.id;

    SELECT COUNT(*) INTO v_other_reqs
    FROM public.food_requests
    WHERE listing_id = v_req.listing_id
      AND status NOT IN ('cancelled'::public.request_status, 'rejected'::public.request_status, 'delivered'::public.request_status, 'completed'::public.request_status);

    IF v_other_reqs = 0 AND v_listing.id IS NOT NULL AND v_listing.status = 'reserved'::public.listing_status THEN
      UPDATE public.food_listings
      SET status = CASE
            WHEN public.is_listing_reactivable(v_listing)
            THEN 'active'::public.listing_status
            ELSE 'expired'::public.listing_status
          END,
          updated_at = NOW()
      WHERE id = v_listing.id;
    END IF;
  END LOOP;

  -- 3. Remove donor listings & dependent requests/tasks in canonical reverse dependency cleanup after locks
  DELETE FROM public.volunteer_tasks vt
  USING public.food_requests fr, public.food_listings fl
  WHERE vt.request_id = fr.id
    AND fr.listing_id = fl.id
    AND fl.donor_id = p_user_id;

  DELETE FROM public.food_requests fr
  USING public.food_listings fl
  WHERE fr.listing_id = fl.id
    AND fl.donor_id = p_user_id;

  DELETE FROM public.food_listings WHERE donor_id = p_user_id;

  -- Clear profile sensitive fields & record pseudonymized audit log entry (survives DELETE CASCADE via SET NULL)
  UPDATE public.profiles
  SET documents = '{}'::jsonb,
      extracted_data = '{}'::jsonb,
      documents_retain_until = NULL,
      updated_at = NOW()
  WHERE id = p_user_id;

  INSERT INTO public.kyc_audit_logs (
    actor_id, target_user_id, actor_ref_hash, target_ref_hash, action, reason
  )
  VALUES (
    p_user_id,
    p_user_id,
    public.audit_user_ref_hash(p_user_id),
    public.audit_user_ref_hash(p_user_id),
    'account_erasure',
    'User completed self-service account deletion; domain data & storage purged'
  );

  UPDATE public.account_deletion_jobs
  SET stage = 'db_cleaned', last_error = NULL, updated_at = NOW()
  WHERE user_id = p_user_id;

  RETURN json_build_object('success', true, 'stage', 'db_cleaned');
EXCEPTION WHEN OTHERS THEN
  RETURN json_build_object('success', false, 'error', 'Database error: ' || SQLERRM);
END;
$$;

REVOKE ALL ON FUNCTION public.cleanup_user_domain_data_for_deletion(UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cleanup_user_domain_data_for_deletion(UUID) TO service_role;

-- Update legacy prepare_user_account_deletion so nothing can bypass 3-role check if invoked
CREATE OR REPLACE FUNCTION public.prepare_user_account_deletion(p_user_id UUID)
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
BEGIN
  RETURN public.begin_user_account_deletion(p_user_id);
END;
$$;

-- ─── 10. Checklist #16: Dedicated support.manage Permission & Ticket Bounds ──
INSERT INTO public.permissions (name, description)
VALUES ('support.manage', 'View and manage user safety & support tickets')
ON CONFLICT (name) DO NOTHING;

DO $$
DECLARE
  v_perm_id UUID;
BEGIN
  SELECT id INTO v_perm_id FROM public.permissions WHERE name = 'support.manage';
  IF v_perm_id IS NOT NULL THEN
    INSERT INTO public.role_permissions (role, permission_id)
    VALUES ('admin'::public.user_role, v_perm_id)
    ON CONFLICT DO NOTHING;
  END IF;
END;
$$;

ALTER TABLE public.support_tickets
  DROP CONSTRAINT IF EXISTS support_tickets_name_len,
  DROP CONSTRAINT IF EXISTS support_tickets_subject_len,
  DROP CONSTRAINT IF EXISTS support_tickets_description_len;

ALTER TABLE public.support_tickets
  ADD CONSTRAINT support_tickets_name_len CHECK (char_length(name) BETWEEN 2 AND 100),
  ADD CONSTRAINT support_tickets_subject_len CHECK (char_length(subject) <= 140),
  ADD CONSTRAINT support_tickets_description_len CHECK (char_length(description) BETWEEN 10 AND 2000);

DROP POLICY IF EXISTS "Users can view own support tickets" ON public.support_tickets;
CREATE POLICY "Users can view own support tickets" ON public.support_tickets
  FOR SELECT TO authenticated
  USING (auth.uid() = user_id OR public.has_permission(auth.uid(), 'support.manage'));

DROP POLICY IF EXISTS "Admins can update support tickets" ON public.support_tickets;
CREATE POLICY "Admins can update support tickets" ON public.support_tickets
  FOR UPDATE TO authenticated
  USING (public.has_permission(auth.uid(), 'support.manage'))
  WITH CHECK (public.has_permission(auth.uid(), 'support.manage'));

-- ─── 11. Checklist #17: Notification Channel Outbox Respecting Preferences ────
CREATE TABLE IF NOT EXISTS public.notification_deliveries (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  notification_id UUID NOT NULL REFERENCES public.notifications(id) ON DELETE CASCADE,
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  channel TEXT NOT NULL CHECK (channel IN ('email', 'push')),
  preference_enabled BOOLEAN NOT NULL,
  status TEXT NOT NULL CHECK (status IN ('pending', 'sent', 'skipped_by_preference', 'provider_unconfigured', 'failed')),
  attempts INT NOT NULL DEFAULT 0,
  error_message TEXT,
  processed_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_notification_deliveries_status_created
  ON public.notification_deliveries (status, created_at ASC);

ALTER TABLE public.notification_deliveries ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.notification_deliveries FROM PUBLIC, anon, authenticated;
GRANT ALL PRIVILEGES ON TABLE public.notification_deliveries TO service_role;

CREATE OR REPLACE FUNCTION public.enqueue_notification_deliveries()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_prefs JSONB;
  v_email_enabled BOOLEAN := TRUE;
  v_push_enabled BOOLEAN := TRUE;
BEGIN
  SELECT notification_preferences INTO v_prefs
  FROM public.profiles
  WHERE id = NEW.user_id;

  IF v_prefs IS NOT NULL THEN
    v_email_enabled := COALESCE((v_prefs->>'email')::boolean, TRUE);
    v_push_enabled  := COALESCE((v_prefs->>'push')::boolean, TRUE);
  END IF;

  INSERT INTO public.notification_deliveries (
    notification_id, user_id, channel, preference_enabled, status, processed_at
  )
  VALUES
    (
      NEW.id,
      NEW.user_id,
      'email',
      v_email_enabled,
      CASE WHEN v_email_enabled THEN 'pending' ELSE 'skipped_by_preference' END,
      CASE WHEN v_email_enabled THEN NULL ELSE NOW() END
    ),
    (
      NEW.id,
      NEW.user_id,
      'push',
      v_push_enabled,
      CASE WHEN v_push_enabled THEN 'pending' ELSE 'skipped_by_preference' END,
      CASE WHEN v_push_enabled THEN NULL ELSE NOW() END
    );

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trigger_enqueue_notification_deliveries ON public.notifications;
CREATE TRIGGER trigger_enqueue_notification_deliveries
  AFTER INSERT ON public.notifications
  FOR EACH ROW
  EXECUTE FUNCTION public.enqueue_notification_deliveries();

-- Reconcile legacy auto_expire_listings & cleanup_stale_requests to enforce canonical lock order (BUG-13)
CREATE OR REPLACE FUNCTION public.auto_expire_listings()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_res JSON;
BEGIN
  v_res := public.reconcile_expired_food_lifecycle();
  IF COALESCE((v_res->>'success')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'auto_expire_listings failed: %', COALESCE(v_res->>'error', v_res::text);
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.cleanup_stale_requests()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_cand RECORD;
BEGIN
  -- Canonical lock order: food_listings -> food_requests -> volunteer_tasks
  FOR v_cand IN
    SELECT fr.id AS request_id, fr.listing_id
    FROM public.food_requests fr
    WHERE fr.status = 'pending'::public.request_status
      AND fr.created_at <= NOW() - INTERVAL '20 minutes'
    ORDER BY fr.listing_id, fr.id
  LOOP
    PERFORM 1 FROM public.food_listings WHERE id = v_cand.listing_id FOR UPDATE;
    PERFORM 1 FROM public.food_requests
    WHERE id = v_cand.request_id AND status = 'pending'::public.request_status
    FOR UPDATE;
    IF NOT FOUND THEN CONTINUE; END IF;

    UPDATE public.volunteer_tasks
    SET status = 'cancelled'::public.volunteer_status,
        cancellation_reason = 'Stale unaccepted request timed out after 20 minutes.',
        cancelled_at = NOW(),
        updated_at = NOW()
    WHERE id IN (
      SELECT id FROM public.volunteer_tasks
      WHERE request_id = v_cand.request_id
        AND status IN ('open'::public.volunteer_status, 'pending_acceptance'::public.volunteer_status)
      ORDER BY id
      FOR UPDATE
    );

    UPDATE public.food_requests
    SET status = 'cancelled'::public.request_status, updated_at = NOW()
    WHERE id = v_cand.request_id;
  END LOOP;
END;
$$;

-- ─── 12. Checklist #15: Non-Silent pg_cron Wrappers & Verified Scheduling ───
CREATE OR REPLACE FUNCTION public.run_scheduled_stale_task_cleanup()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_res JSON;
BEGIN
  v_res := public.auto_expire_stale_tasks();
  IF COALESCE((v_res->>'success')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'Scheduled stale task cleanup failed: %', COALESCE(v_res->>'error', v_res::text);
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.run_scheduled_stale_task_cleanup() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.run_scheduled_stale_task_cleanup() TO service_role;

CREATE OR REPLACE FUNCTION public.run_scheduled_kyc_retention_purge()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_res JSON;
BEGIN
  v_res := public.purge_expired_kyc_artifacts();
  IF COALESCE((v_res->>'success')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'Scheduled KYC retention purge failed: %', COALESCE(v_res->>'error', v_res::text);
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.run_scheduled_kyc_retention_purge() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.run_scheduled_kyc_retention_purge() TO service_role;

DO $$
DECLARE
  v_job RECORD;
BEGIN
  IF to_regnamespace('cron') IS NULL OR to_regclass('cron.job') IS NULL THEN
    BEGIN
      CREATE EXTENSION IF NOT EXISTS pg_cron;
    EXCEPTION WHEN OTHERS THEN
      IF current_setting('app.allow_missing_pg_cron', true) = 'true' THEN
        RAISE WARNING 'pg_cron extension unavailable in local test harness: %', SQLERRM;
      ELSE
        RAISE EXCEPTION 'pg_cron extension is required in production for stale-task and KYC retention scheduling: %', SQLERRM;
      END IF;
    END;
  END IF;

  IF to_regnamespace('cron') IS NOT NULL AND to_regclass('cron.job') IS NOT NULL THEN
    FOR v_job IN
      SELECT jobid FROM cron.job
      WHERE jobname IN ('auto-expire-stale-tasks', 'purge-expired-kyc-artifacts')
    LOOP
      PERFORM cron.unschedule(v_job.jobid);
    END LOOP;

    PERFORM cron.schedule(
      'auto-expire-stale-tasks',
      '* * * * *',
      'SELECT public.run_scheduled_stale_task_cleanup();'
    );

    PERFORM cron.schedule(
      'purge-expired-kyc-artifacts',
      '0 * * * *',
      'SELECT public.run_scheduled_kyc_retention_purge();'
    );
  END IF;
END;
$$;

COMMIT;
