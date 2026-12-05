-- =============================================================================
-- Migration: 20261205030000_account_preferences_and_safety_reports.sql
-- Description (AUD-10, AUD-12, AUD-13):
--   1. AUD-12: Adds `notification_preferences` JSONB column on `public.profiles`.
--   2. AUD-13: Adds `public.support_tickets` for persisted safety/abuse and
--      support reports with admin-only read/manage RLS policies.
--   3. AUD-10: Adds `public.prepare_user_account_deletion(UUID)` (service_role
--      only) to release assigned/pending volunteer obligations safely, block
--      deletion during active picked_up deliveries, clear FK dependencies, and
--      return Storage object paths for erasure.
-- =============================================================================

BEGIN;

-- ─── 1. AUD-12: Persisted Notification Preferences ───────────────────────────
ALTER TABLE public.profiles
  ADD COLUMN IF NOT EXISTS notification_preferences JSONB NOT NULL DEFAULT '{"email": true, "push": true}'::jsonb;

-- ─── 2. AUD-13: Safety & Support Ticket Persistence ──────────────────────────
CREATE TABLE IF NOT EXISTS public.support_tickets (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID REFERENCES auth.users(id) ON DELETE SET NULL,
  name TEXT NOT NULL,
  email TEXT NOT NULL,
  category TEXT NOT NULL CHECK (category IN ('Account Access', 'Delivery Tracking', 'Safety Incident', 'General Feedback')),
  severity TEXT NOT NULL DEFAULT 'normal' CHECK (severity IN ('normal', 'high', 'critical')),
  subject TEXT NOT NULL DEFAULT '',
  description TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'in_review', 'resolved', 'dismissed')),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_support_tickets_status_created
  ON public.support_tickets (status, created_at DESC);

ALTER TABLE public.support_tickets ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.support_tickets FROM PUBLIC, anon, authenticated;

DROP POLICY IF EXISTS "Users can view own support tickets" ON public.support_tickets;
CREATE POLICY "Users can view own support tickets" ON public.support_tickets
  FOR SELECT TO authenticated
  USING (auth.uid() = user_id OR public.has_permission(auth.uid(), 'users.read'));

DROP POLICY IF EXISTS "Admins can update support tickets" ON public.support_tickets;
CREATE POLICY "Admins can update support tickets" ON public.support_tickets
  FOR UPDATE TO authenticated
  USING (public.has_permission(auth.uid(), 'users.read'))
  WITH CHECK (public.has_permission(auth.uid(), 'users.read'));

GRANT SELECT ON TABLE public.support_tickets TO authenticated;
GRANT UPDATE (status, updated_at) ON TABLE public.support_tickets TO authenticated;
GRANT ALL PRIVILEGES ON TABLE public.support_tickets TO service_role;

-- ─── 3. AUD-10: Safe Account Deletion Pre-Flight & FK Cleanup (service_role) ─
CREATE OR REPLACE FUNCTION public.prepare_user_account_deletion(
  p_user_id UUID
)
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_docs JSONB;
  v_identity_paths TEXT[] := ARRAY[]::TEXT[];
  v_listing_urls TEXT[] := ARRAY[]::TEXT[];
  v_req RECORD;
  v_other_reqs INT;
BEGIN
  IF p_user_id IS NULL THEN
    RETURN json_build_object('success', false, 'error', 'User ID is required.');
  END IF;

  -- Block deletion while the volunteer is physically holding undelivered food
  IF EXISTS (
    SELECT 1 FROM public.volunteer_tasks
    WHERE volunteer_id = p_user_id
      AND status = 'picked_up'::public.volunteer_status
  ) THEN
    RETURN json_build_object(
      'success', false,
      'code', 'ACTIVE_DELIVERY',
      'error', 'Complete or record safe disposal for active picked-up deliveries before deleting your account.'
    );
  END IF;

  -- Collect stored KYC paths for bucket removal
  SELECT documents INTO v_docs
  FROM public.profiles
  WHERE id = p_user_id;

  IF v_docs IS NOT NULL THEN
    SELECT COALESCE(ARRAY_AGG(val), ARRAY[]::TEXT[])
    INTO v_identity_paths
    FROM (
      SELECT value #>> '{}' AS val
      FROM jsonb_each(v_docs)
      WHERE jsonb_typeof(value) = 'string'
    ) docs_sub
    WHERE val LIKE ('verification/' || p_user_id::text || '/%');
  END IF;

  -- Collect listing image URLs for storage cleanup
  SELECT COALESCE(ARRAY_AGG(image_url), ARRAY[]::TEXT[])
  INTO v_listing_urls
  FROM public.food_listings
  WHERE donor_id = p_user_id
    AND image_url IS NOT NULL;

  -- 1. Release pending_acceptance / assigned volunteer tasks back to the open pool
  FOR v_req IN
    SELECT id, request_id
    FROM public.volunteer_tasks
    WHERE volunteer_id = p_user_id
      AND status IN ('pending_acceptance'::public.volunteer_status, 'assigned'::public.volunteer_status)
    FOR UPDATE
  LOOP
    DELETE FROM public.volunteer_tasks WHERE id = v_req.id;

    UPDATE public.food_requests
    SET status = 'pending'::public.request_status,
        updated_at = NOW()
    WHERE id = v_req.request_id
      AND status IN ('assigned'::public.request_status, 'pending'::public.request_status);

    IF NOT EXISTS (
      SELECT 1 FROM public.volunteer_tasks
      WHERE request_id = v_req.request_id
        AND status = 'open'::public.volunteer_status
    ) THEN
      INSERT INTO public.volunteer_tasks (request_id, volunteer_id, status, created_at, updated_at)
      VALUES (v_req.request_id, NULL, 'open'::public.volunteer_status, NOW(), NOW());
    END IF;
  END LOOP;

  -- Unlink terminal tasks from deleted volunteer so delivery audit trail stays intact
  UPDATE public.volunteer_tasks
  SET volunteer_id = NULL,
      updated_at = NOW()
  WHERE volunteer_id = p_user_id;

  -- 2. Cancel/delete food_requests submitted by this receiver (releasing reserved donor listings)
  FOR v_req IN
    SELECT id, listing_id, status
    FROM public.food_requests
    WHERE receiver_id = p_user_id
    FOR UPDATE
  LOOP
    DELETE FROM public.volunteer_tasks WHERE request_id = v_req.id;
    DELETE FROM public.food_requests WHERE id = v_req.id;

    SELECT COUNT(*) INTO v_other_reqs
    FROM public.food_requests
    WHERE listing_id = v_req.listing_id
      AND status NOT IN ('cancelled'::public.request_status, 'delivered'::public.request_status);

    IF v_other_reqs = 0 THEN
      UPDATE public.food_listings
      SET status = 'active'::public.listing_status,
          updated_at = NOW()
      WHERE id = v_req.listing_id
        AND status = 'reserved'::public.listing_status;
    END IF;
  END LOOP;

  -- 3. Remove dependent tasks/requests and food_listings owned by this donor
  DELETE FROM public.volunteer_tasks vt
  USING public.food_requests fr, public.food_listings fl
  WHERE vt.request_id = fr.id
    AND fr.listing_id = fl.id
    AND fl.donor_id = p_user_id;

  DELETE FROM public.food_requests fr
  USING public.food_listings fl
  WHERE fr.listing_id = fl.id
    AND fl.donor_id = p_user_id;

  DELETE FROM public.food_listings
  WHERE donor_id = p_user_id;

  RETURN json_build_object(
    'success', true,
    'identity_paths', to_json(v_identity_paths),
    'listing_urls', to_json(v_listing_urls)
  );
EXCEPTION WHEN OTHERS THEN
  RETURN json_build_object('success', false, 'error', 'Database error: ' || SQLERRM);
END;
$$;

REVOKE ALL ON FUNCTION public.prepare_user_account_deletion(UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.prepare_user_account_deletion(UUID) TO service_role;

COMMIT;
