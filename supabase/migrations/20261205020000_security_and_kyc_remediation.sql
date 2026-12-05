-- =============================================================================
-- Migration: 20261205020000_security_and_kyc_remediation.sql
-- Description (AUD-06, AUD-07, AUD-08):
--   1. AUD-06: Adds shared PostgreSQL rate limiting (`qr_verification_attempts`)
--      enforced atomically inside `verify_qr_token()`, protecting both Express
--      serverless instances and direct Supabase RPC calls.
--   2. AUD-07: Redacts any full 12-digit Aadhaar numbers from `extracted_data`,
--      adds KYC retention timestamps (`kyc_reviewed_at`, `documents_retain_until`),
--      establishes `kyc_audit_logs` + `log_kyc_document_access()`, updates
--      `admin_update_kyc_status()` to audit decisions and set retention expiry,
--      and schedules `purge_expired_kyc_artifacts()`.
--   3. AUD-08: Enforces 5 MiB limit + strict JPEG/PNG/WebP MIME allowlist on
--      the private `identity_docs` bucket (and 3 MiB on `task_proofs`), and
--      adds owner DELETE policy for KYC document cleanup.
-- =============================================================================

BEGIN;

-- ─── 1. AUD-06: Shared DB Rate Limiting for QR Verification ──────────────────
CREATE TABLE IF NOT EXISTS public.qr_verification_attempts (
  user_id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  window_start TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  failures INT NOT NULL DEFAULT 0,
  blocked_until TIMESTAMPTZ
);

ALTER TABLE public.qr_verification_attempts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.qr_verification_attempts FROM PUBLIC, anon, authenticated;
GRANT ALL PRIVILEGES ON TABLE public.qr_verification_attempts TO service_role;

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
  v_task RECORD;
  v_request RECORD;
  v_listing RECORD;
  v_attempt RECORD;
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

  -- KYC check: Volunteer must have role = volunteer and verification_status = approved
  SELECT verification_status INTO v_volunteer_status
  FROM public.profiles
  WHERE id = auth.uid() AND role = 'volunteer'::public.user_role;

  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'Unauthorized: only registered volunteers can verify QR codes.');
  END IF;

  IF v_volunteer_status IS DISTINCT FROM 'approved' THEN
    RETURN json_build_object('success', false, 'error', 'Volunteer identity verification required before verifying tasks.');
  END IF;

  -- Authoritative database-enforced rate limit: 5 failed attempts per volunteer per 60s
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

  SELECT * INTO v_task
  FROM public.volunteer_tasks
  WHERE pickup_qr_token = p_token
  FOR UPDATE;

  IF FOUND THEN
    v_type := 'pickup';
  ELSE
    SELECT * INTO v_task
    FROM public.volunteer_tasks
    WHERE delivery_qr_token = p_token
    FOR UPDATE;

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
    v_type := 'delivery';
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

  -- Lock request and food listing atomically alongside the task
  SELECT * INTO v_request
  FROM public.food_requests
  WHERE id = v_task.request_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'Associated food request not found.');
  END IF;

  SELECT * INTO v_listing
  FROM public.food_listings
  WHERE id = v_request.listing_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'Associated food listing not found.');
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

    -- Revalidate actual food safety expiry atomically at pickup time
    IF v_listing.expiry_time IS NOT NULL AND v_listing.expiry_time <= NOW() THEN
      UPDATE public.food_listings
      SET status = 'expired'::public.listing_status,
          updated_at = NOW()
      WHERE id = v_listing.id;

      UPDATE public.volunteer_tasks
      SET status = 'cancelled'::public.volunteer_status,
          cancellation_reason = 'UNSAFE_HANDOFF (food_expired_before_pickup): Food listing passed safety expiry prior to pickup',
          cancelled_at = NOW(),
          unsafe_handoff_at = NOW(),
          unsafe_handoff_reason = 'food_expired_before_pickup',
          pickup_qr_token = NULL,
          delivery_qr_token = NULL,
          pickup_qr_used = true,
          delivery_qr_used = true,
          pickup_qr_expires_at = NOW(),
          delivery_qr_expires_at = NOW(),
          updated_at = NOW()
      WHERE id = v_task.id
         OR (request_id = v_request.id AND status NOT IN ('cancelled'::public.volunteer_status, 'delivered'::public.volunteer_status, 'completed'::public.volunteer_status));

      UPDATE public.food_requests
      SET status = 'cancelled'::public.request_status,
          updated_at = NOW()
      WHERE id = v_request.id;

      INSERT INTO public.notifications (user_id, title, message, type, link)
      VALUES
        (
          v_listing.donor_id,
          'Pickup Blocked — Food Expired',
          'Pickup for "' || COALESCE(v_listing.title, 'Food Listing') || '" was blocked because the safety expiry time passed. The listing has been marked expired.',
          'status_update',
          '/listings'
        ),
        (
          v_request.receiver_id,
          'Pickup Cancelled — Food Expired',
          'Delivery for "' || COALESCE(v_listing.title, 'Food Listing') || '" was cancelled at pickup because the food passed its safety expiry time.',
          'status_update',
          '/requests'
        );

      RETURN json_build_object(
        'success', false,
        'code', 'FOOD_EXPIRED',
        'unsafe_handoff_required', false,
        'task_id', v_task.id,
        'error', 'Pickup blocked: food has passed its safety expiry time and cannot be distributed.'
      );
    END IF;

    IF v_listing.pickup_window_start IS NOT NULL AND NOW() < v_listing.pickup_window_start THEN
      RETURN json_build_object(
        'success', false,
        'code', 'PICKUP_WINDOW_NOT_OPEN',
        'unsafe_handoff_required', false,
        'task_id', v_task.id,
        'error', 'Pickup blocked: the scheduled pickup window has not opened yet.'
      );
    END IF;

    IF v_listing.pickup_window_end IS NOT NULL AND NOW() > v_listing.pickup_window_end THEN
      RETURN json_build_object(
        'success', false,
        'code', 'PICKUP_WINDOW_CLOSED',
        'unsafe_handoff_required', false,
        'task_id', v_task.id,
        'error', 'Pickup blocked: the scheduled pickup window has closed.'
      );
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
        UPDATE public.food_listings
        SET status = 'expired'::public.listing_status,
            updated_at = NOW()
        WHERE id = v_listing.id;
      END IF;

      UPDATE public.volunteer_tasks
      SET delivery_qr_token = NULL,
          delivery_qr_used = true,
          delivery_qr_expires_at = NOW(),
          updated_at = NOW()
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

    UPDATE public.food_requests
    SET status = 'delivered'::public.request_status, updated_at = NOW()
    WHERE id = v_task.request_id;

    UPDATE public.food_listings
    SET status = 'completed'::public.listing_status, updated_at = NOW()
    WHERE id = v_listing.id;
  END IF;

  -- Reset failed attempt counter on successful verification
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

REVOKE ALL ON FUNCTION public.verify_qr_token(TEXT, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.verify_qr_token(TEXT, UUID) TO authenticated;

-- ─── 2. AUD-07: Data Minimization, Retention & Audited Admin KYC Access ──────
ALTER TABLE public.profiles
  ADD COLUMN IF NOT EXISTS kyc_reviewed_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS documents_retain_until TIMESTAMPTZ;

-- Redact any historical plaintext 12-digit Aadhaar numbers stored in extracted_data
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

CREATE TABLE IF NOT EXISTS public.kyc_audit_logs (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  actor_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  target_user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  action TEXT NOT NULL CHECK (action IN ('view_documents', 'approve_kyc', 'reject_kyc', 'reset_pending', 'retention_purge', 'user_delete_docs')),
  reason TEXT,
  metadata JSONB NOT NULL DEFAULT '{}'::jsonb,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_kyc_audit_logs_target ON public.kyc_audit_logs (target_user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_kyc_audit_logs_actor ON public.kyc_audit_logs (actor_id, created_at DESC);

ALTER TABLE public.kyc_audit_logs ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.kyc_audit_logs FROM PUBLIC, anon, authenticated;

DROP POLICY IF EXISTS "Admins can read KYC audit logs" ON public.kyc_audit_logs;
CREATE POLICY "Admins can read KYC audit logs" ON public.kyc_audit_logs
  FOR SELECT TO authenticated
  USING (public.has_permission(auth.uid(), 'users.verify'));

GRANT SELECT ON TABLE public.kyc_audit_logs TO authenticated;
GRANT ALL PRIVILEGES ON TABLE public.kyc_audit_logs TO service_role;

-- Audit RPC when an administrator opens a KYC document preview
CREATE OR REPLACE FUNCTION public.log_kyc_document_access(
  p_target_user_id UUID,
  p_docs_accessed TEXT[] DEFAULT ARRAY[]::TEXT[]
)
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
BEGIN
  IF auth.uid() IS NULL OR NOT public.has_permission(auth.uid(), 'users.verify') THEN
    RETURN json_build_object('success', false, 'error', 'Unauthorized');
  END IF;

  INSERT INTO public.kyc_audit_logs (actor_id, target_user_id, action, metadata)
  VALUES (
    auth.uid(),
    p_target_user_id,
    'view_documents',
    jsonb_build_object('docs', COALESCE(p_docs_accessed, ARRAY[]::TEXT[]))
  );

  RETURN json_build_object('success', true);
EXCEPTION WHEN OTHERS THEN
  RETURN json_build_object('success', false, 'error', SQLERRM);
END;
$$;

REVOKE ALL ON FUNCTION public.log_kyc_document_access(UUID, TEXT[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.log_kyc_document_access(UUID, TEXT[]) TO authenticated;

-- Update admin_update_kyc_status to set retention window & record audit logs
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
    SET verification_status    = 'pending',
        kyc_reviewed_at        = NULL,
        documents_retain_until = NULL,
        updated_at             = NOW()
    WHERE id = p_user_id;
  END IF;

  GET DIAGNOSTICS v_rows_affected = ROW_COUNT;

  IF v_rows_affected = 0 THEN
    RETURN json_build_object('success', false, 'error', 'User not found or no rows updated.');
  END IF;

  INSERT INTO public.kyc_audit_logs (actor_id, target_user_id, action, reason)
  VALUES (auth.uid(), p_user_id, v_action, p_rejection_reason);

  RETURN json_build_object('success', true, 'affected', v_rows_affected);
EXCEPTION WHEN OTHERS THEN
  RETURN json_build_object('success', false, 'error', SQLERRM);
END;
$$;

REVOKE ALL ON FUNCTION public.admin_update_kyc_status(UUID, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_update_kyc_status(UUID, TEXT, TEXT) TO authenticated;

-- Purge expired KYC document references and extracted fields from profiles
CREATE OR REPLACE FUNCTION public.purge_expired_kyc_artifacts()
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_row RECORD;
  v_count INT := 0;
BEGIN
  FOR v_row IN
    SELECT id
    FROM public.profiles
    WHERE documents_retain_until IS NOT NULL
      AND documents_retain_until <= NOW()
      AND (documents <> '{}'::jsonb OR extracted_data <> '{}'::jsonb)
    FOR UPDATE
  LOOP
    UPDATE public.profiles
    SET documents = '{}'::jsonb,
        extracted_data = '{}'::jsonb,
        documents_retain_until = NULL,
        updated_at = NOW()
    WHERE id = v_row.id;

    INSERT INTO public.kyc_audit_logs (actor_id, target_user_id, action, reason)
    VALUES (v_row.id, v_row.id, 'retention_purge', 'Automatic post-review KYC data retention purge');

    v_count := v_count + 1;
  END LOOP;

  RETURN json_build_object('success', true, 'purged_count', v_count);
EXCEPTION WHEN OTHERS THEN
  RETURN json_build_object('success', false, 'error', SQLERRM);
END;
$$;

REVOKE ALL ON FUNCTION public.purge_expired_kyc_artifacts() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.purge_expired_kyc_artifacts() TO service_role;

DO $$
BEGIN
  IF to_regnamespace('cron') IS NOT NULL AND to_regclass('cron.job') IS NOT NULL THEN
    IF NOT EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'purge-expired-kyc-artifacts') THEN
      PERFORM cron.schedule(
        'purge-expired-kyc-artifacts',
        '0 3 * * *',
        'SELECT public.purge_expired_kyc_artifacts();'
      );
    END IF;
  END IF;
END;
$$;

-- Protect retention/review audit fields in trigger_protect_kyc_fields
CREATE OR REPLACE FUNCTION public.protect_kyc_fields()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_uid TEXT;
  v_prefix TEXT;
  v_key TEXT;
  v_value JSONB;
  v_path TEXT;
BEGIN
  IF auth.role() = 'authenticated'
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
      END IF;
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

-- ─── 3. AUD-08: Storage Bucket File-Size & MIME Restrictions ─────────────────
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES (
  'identity_docs',
  'identity_docs',
  false,
  5242880,
  ARRAY['image/jpeg', 'image/png', 'image/webp']
)
ON CONFLICT (id) DO UPDATE SET
  public = false,
  file_size_limit = 5242880,
  allowed_mime_types = ARRAY['image/jpeg', 'image/png', 'image/webp'];

INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES (
  'task_proofs',
  'task_proofs',
  false,
  3145728,
  ARRAY['image/jpeg', 'image/png', 'image/webp']
)
ON CONFLICT (id) DO UPDATE SET
  public = false,
  file_size_limit = 3145728,
  allowed_mime_types = ARRAY['image/jpeg', 'image/png', 'image/webp'];

-- Allow users to delete their own identity documents cleanly for self-service privacy erasure
DROP POLICY IF EXISTS "Users can delete their own docs" ON storage.objects;
CREATE POLICY "Users can delete their own docs" ON storage.objects
  FOR DELETE TO authenticated
  USING (
    bucket_id = 'identity_docs'
    AND (storage.foldername(name))[1] = 'verification'
    AND auth.uid()::text = (storage.foldername(name))[2]
  );

COMMIT;
