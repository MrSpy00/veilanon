-- ============================================================================
-- veilanon — self-hosted pre-migration checks (run BEFORE app migrations)
-- ----------------------------------------------------------------------------
-- Run inside the self-hosted `db` container as `postgres`, after the Supabase
-- stack is healthy so GoTrue (auth schema) and Storage (storage schema) have
-- completed their own bootstrap migrations.
-- ============================================================================

DO $$
BEGIN
  IF to_regclass('auth.users') IS NULL THEN
    RAISE EXCEPTION 'auth.users bulunamadi: auth servisi hazir degil (docker compose ps auth)';
  END IF;
  IF to_regclass('storage.objects') IS NULL OR to_regclass('storage.buckets') IS NULL THEN
    RAISE EXCEPTION 'storage.objects/storage.buckets bulunamadi: storage servisi hazir degil';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime') THEN
    EXECUTE 'CREATE PUBLICATION supabase_realtime';
    RAISE NOTICE 'supabase_realtime publication created';
  ELSE
    RAISE NOTICE 'supabase_realtime publication already exists';
  END IF;
END $$;
