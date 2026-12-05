-- Schedule stale pending_acceptance volunteer task recovery directly in Postgres via pg_cron.
-- External GitHub Actions schedules can lag by hours; running inside Postgres every minute
-- ensures unaccepted assignments revert to open within ~1 minute of hitting the 10-minute threshold.
BEGIN;

DO $$
BEGIN
  IF to_regnamespace('cron') IS NOT NULL AND to_regclass('cron.job') IS NOT NULL THEN
    IF NOT EXISTS (
      SELECT 1 FROM cron.job WHERE jobname = 'auto-expire-stale-tasks'
    ) THEN
      PERFORM cron.schedule(
        'auto-expire-stale-tasks',
        '* * * * *',
        'SELECT public.auto_expire_stale_tasks();'
      );
    END IF;
  ELSE
    RAISE NOTICE 'pg_cron extension is not active; skipping auto-expire-stale-tasks schedule.';
  END IF;
END;
$$;

COMMIT;
