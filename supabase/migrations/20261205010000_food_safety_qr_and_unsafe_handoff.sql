-- =============================================================================
-- Migration: 20261205010000_food_safety_qr_and_unsafe_handoff.sql
-- Description (AUD-04):
--   1. Adds unsafe-handoff audit columns to public.volunteer_tasks while
--      preserving strict QR column-access restrictions.
--   2. Revalidates food listing status, expiry_time, and pickup window inside
--      generate_qr_token and atomically inside verify_qr_token (FOR UPDATE).
--   3. Automatically expires listings/requests/tasks if food expires prior to
--      pickup verification, and blocks delivery verification if food expires
--      during transit.
--   4. Introduces report_unsafe_food_handoff() RPC so volunteers can safely
--      close in-transit or pickup tasks when food expires or spoils, without
--      re-listing unsafe food or trapping picked_up tasks.
-- =============================================================================

BEGIN;

-- ─── 1. Audit columns for unsafe/expired food handoffs ────────────────────────
ALTER TABLE public.volunteer_tasks
  ADD COLUMN IF NOT EXISTS unsafe_handoff_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS unsafe_handoff_reason TEXT,
  ADD COLUMN IF NOT EXISTS disposal_confirmed BOOLEAN NOT NULL DEFAULT false;

-- Preserve QR token column isolation while allowing authenticated reads of safe incident metadata
GRANT SELECT (
  unsafe_handoff_at,
  unsafe_handoff_reason,
  disposal_confirmed
) ON TABLE public.volunteer_tasks TO authenticated;

GRANT ALL PRIVILEGES ON TABLE public.volunteer_tasks TO service_role;

-- ─── 2. Harden generate_qr_token with food expiry & pickup-window checks ──────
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
  v_task RECORD;
  v_request RECORD;
  v_listing RECORD;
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

  SELECT * INTO v_task
  FROM public.volunteer_tasks
  WHERE id = p_task_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'Task not found.');
  END IF;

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

  IF p_type = 'pickup' THEN
    IF v_caller_id IS DISTINCT FROM v_listing.donor_id AND NOT v_is_admin THEN
      RETURN json_build_object('success', false, 'error', 'Unauthorized: only the listing donor can generate the pickup QR.');
    END IF;

    IF v_task.status <> 'assigned'::public.volunteer_status THEN
      RETURN json_build_object('success', false, 'error', 'Pickup QR can only be generated when task is assigned.');
    END IF;

    IF v_listing.status IN ('expired'::public.listing_status, 'cancelled'::public.listing_status, 'completed'::public.listing_status) THEN
      RETURN json_build_object('success', false, 'error', 'Cannot generate pickup QR: food listing is ' || v_listing.status::text || '.');
    END IF;

    IF v_listing.expiry_time IS NOT NULL AND v_listing.expiry_time <= NOW() THEN
      RETURN json_build_object('success', false, 'error', 'Cannot generate pickup QR: food listing has passed its safety expiry time.');
    END IF;

    IF v_listing.pickup_window_start IS NOT NULL AND NOW() < v_listing.pickup_window_start THEN
      RETURN json_build_object('success', false, 'error', 'Cannot generate pickup QR: the pickup window has not opened yet.');
    END IF;

    IF v_listing.pickup_window_end IS NOT NULL AND NOW() > v_listing.pickup_window_end THEN
      RETURN json_build_object('success', false, 'error', 'Cannot generate pickup QR: the pickup window has already closed.');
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

REVOKE ALL ON FUNCTION public.generate_qr_token(UUID, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.generate_qr_token(UUID, TEXT) TO authenticated;

-- ─── 3. Atomically Revalidate Food Expiry & Pickup Window in verify_qr_token ───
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
  v_type TEXT;
  v_volunteer_status TEXT;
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
      RETURN json_build_object('success', false, 'error', 'Invalid or unknown QR code.');
    END IF;
    v_type := 'delivery';
  END IF;

  IF v_task.volunteer_id IS DISTINCT FROM p_volunteer_id THEN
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
      RETURN json_build_object('success', false, 'error', 'This QR code has already been used.');
    END IF;
    IF v_task.pickup_qr_expires_at IS NULL OR v_task.pickup_qr_expires_at < NOW() THEN
      RETURN json_build_object('success', false, 'error', 'QR code has expired. Please ask for a new one.');
    END IF;
    IF v_task.status <> 'assigned'::public.volunteer_status THEN
      RETURN json_build_object('success', false, 'error', 'Task is not in the correct state for pickup verification.');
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
      -- Mark listing expired BEFORE cancelling request so release_listing_on_cancel never re-activates it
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

    -- Revalidate structured pickup window atomically at pickup time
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
      RETURN json_build_object('success', false, 'error', 'This QR code has already been used.');
    END IF;
    IF v_task.delivery_qr_expires_at IS NULL OR v_task.delivery_qr_expires_at < NOW() THEN
      RETURN json_build_object('success', false, 'error', 'QR code has expired. Please ask for a new one.');
    END IF;
    IF v_task.status NOT IN ('picked_up'::public.volunteer_status) THEN
      RETURN json_build_object('success', false, 'error', 'Pickup must be completed before delivery verification.');
    END IF;

    -- Block delivery if food expired or was cancelled during transportation
    IF v_listing.status IN ('expired'::public.listing_status, 'cancelled'::public.listing_status)
       OR (v_listing.expiry_time IS NOT NULL AND v_listing.expiry_time <= NOW()) THEN
      IF v_listing.status <> 'cancelled'::public.listing_status THEN
        UPDATE public.food_listings
        SET status = 'expired'::public.listing_status,
            updated_at = NOW()
        WHERE id = v_listing.id;
      END IF;

      -- Burn current delivery QR token so it cannot be retried/bypassed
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

-- ─── 4. Explicit Unsafe / Expired Food Handoff & Safe Disposal Workflow ──────
-- Allows an assigned volunteer to safely close a pickup or in-transit delivery
-- task when food has expired or spoiled (either before or during transit).
-- Unlike abort_volunteer_task(), this NEVER returns expired/unsafe food back
-- into the broadcast pool; it expires the food listing first, burns all QR
-- tokens, cancels the request, records disposal confirmation, and alerts parties.
CREATE OR REPLACE FUNCTION public.report_unsafe_food_handoff(
  p_task_id UUID,
  p_volunteer_id UUID,
  p_reason TEXT,
  p_notes TEXT DEFAULT NULL,
  p_disposal_confirmed BOOLEAN DEFAULT TRUE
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
  v_volunteer_status TEXT;
  v_volunteer_name TEXT;
  v_clean_reason TEXT;
  v_clean_notes TEXT;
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

  IF p_disposal_confirmed IS DISTINCT FROM TRUE THEN
    RETURN json_build_object('success', false, 'error', 'Please confirm the expired or unsafe food will not be distributed and will be safely disposed.');
  END IF;

  v_clean_reason := NULLIF(btrim(COALESCE(p_reason, '')), '');
  IF v_clean_reason IS NULL THEN
    RETURN json_build_object('success', false, 'error', 'A food safety reason is required.');
  END IF;

  v_clean_notes := NULLIF(btrim(COALESCE(p_notes, '')), '');
  v_combined_reason := 'UNSAFE_HANDOFF (' || left(v_clean_reason, 120) || ')' ||
    CASE WHEN v_clean_notes IS NOT NULL THEN ': ' || left(v_clean_notes, 500) ELSE '' END;

  SELECT * INTO v_task
  FROM public.volunteer_tasks
  WHERE id = p_task_id AND volunteer_id = p_volunteer_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'Task not found or you are not assigned to this task.');
  END IF;

  IF v_task.status = 'cancelled'::public.volunteer_status AND v_task.unsafe_handoff_at IS NOT NULL THEN
    RETURN json_build_object(
      'success', true,
      'already_recorded', true,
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

  -- Mark listing expired FIRST so trigger_release_listing_on_cancel never re-activates it
  IF v_listing.status <> 'cancelled'::public.listing_status THEN
    UPDATE public.food_listings
    SET status = 'expired'::public.listing_status,
        updated_at = NOW()
    WHERE id = v_listing.id;
  END IF;

  -- Close volunteer task with explicit disposal audit trail & burn all QR tokens
  UPDATE public.volunteer_tasks
  SET status = 'cancelled'::public.volunteer_status,
      cancellation_reason = v_combined_reason,
      cancelled_at = NOW(),
      unsafe_handoff_at = NOW(),
      unsafe_handoff_reason = left(v_clean_reason, 120),
      disposal_confirmed = TRUE,
      pickup_qr_token = NULL,
      delivery_qr_token = NULL,
      pickup_qr_used = TRUE,
      delivery_qr_used = TRUE,
      pickup_qr_expires_at = NOW(),
      delivery_qr_expires_at = NOW(),
      updated_at = NOW()
  WHERE id = v_task.id
     OR (request_id = v_request.id AND status NOT IN ('cancelled'::public.volunteer_status, 'delivered'::public.volunteer_status, 'completed'::public.volunteer_status));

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
      'Volunteer (' || COALESCE(v_volunteer_name, 'Assigned Courier') || ') reported "' || COALESCE(v_listing.title, 'Food Listing') || '" as unsafe/expired (' || left(v_clean_reason, 120) || '). Delivery was halted for food safety.',
      'status_update',
      '/listings'
    ),
    (
      v_request.receiver_id,
      'Delivery Cancelled — Food Safety Hold',
      'Your delivery for "' || COALESCE(v_listing.title, 'Food Listing') || '" was halted because the food expired or was unsafe during transport (' || left(v_clean_reason, 120) || ').',
      'status_update',
      '/requests'
    );

  RETURN json_build_object(
    'success', true,
    'unsafe_handoff_recorded', true,
    'task_status', 'cancelled',
    'listing_status', 'expired'
  );
EXCEPTION WHEN OTHERS THEN
  RETURN json_build_object('success', false, 'error', 'Database error: ' || SQLERRM);
END;
$$;

REVOKE ALL ON FUNCTION public.report_unsafe_food_handoff(UUID, UUID, TEXT, TEXT, BOOLEAN) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.report_unsafe_food_handoff(UUID, UUID, TEXT, TEXT, BOOLEAN) TO authenticated;

COMMIT;
