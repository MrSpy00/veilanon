-- ============================================================================
-- veilanon — self-hosted post-migration hardening & verification
-- Run AFTER all supabase/migrations/*.sql have been applied successfully.
-- ============================================================================

-- ── 1. Remove unused/dangerous RPCs ─────────────────────────────────────────
DROP FUNCTION IF EXISTS public.exec_sql(text);
-- 20260820170000 added a 3-arg overload with p_caller_user_id (allows callers to
-- spoof membership) alongside the original 2-arg create_dm_channel; the overload
-- also makes PostgREST/Postgres RPC calls with the two documented arguments
-- ambiguous. Drop it so the original 2-arg (auth.uid()-bound) version is used.
DROP FUNCTION IF EXISTS public.create_dm_channel(uuid, uuid, uuid);

-- ── 2. Default privileges for future objects (matches Supabase v0.8.7) ──────
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
  REVOKE SELECT, INSERT, UPDATE, DELETE ON TABLES FROM anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
  REVOKE USAGE, SELECT, UPDATE ON SEQUENCES FROM anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
  REVOKE EXECUTE ON FUNCTIONS FROM anon, authenticated, service_role;

-- ── 3. Final least-privilege grants for the public schema ───────────────────
-- App data: authenticated + service_role only.
-- Public directory lookups: users + devices SELECT for anon (profile search /
-- E2EE device key lookup needs this before sign-up).
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM anon, public;
REVOKE ALL ON ALL ROUTINES IN SCHEMA public FROM anon, public;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
GRANT ALL ON ALL TABLES IN SCHEMA public TO authenticated, service_role;
GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO authenticated, service_role;
GRANT ALL ON ALL ROUTINES IN SCHEMA public TO authenticated, service_role;
GRANT SELECT ON public.users, public.devices TO anon;

-- ── 4. Storage: table privileges + RLS must stay enabled ────────────────────
GRANT USAGE ON SCHEMA storage TO anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON storage.objects TO anon, authenticated;
GRANT SELECT ON storage.buckets TO anon, authenticated;

DO $$
DECLARE
  missing text;
  without_rls text;
  bucket_count integer;
  storage_policy_count integer;
BEGIN
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'storage.objects'::regclass) THEN
    RAISE EXCEPTION 'storage.objects RLS is not enabled';
  END IF;

  SELECT string_agg(name, ',') INTO missing
  FROM (VALUES ('files'), ('avatars'), ('banners')) AS b(name)
  WHERE NOT EXISTS (SELECT 1 FROM storage.buckets sb WHERE sb.id = b.name);
  IF missing IS NOT NULL THEN
    RAISE EXCEPTION 'missing storage buckets: %', missing;
  END IF;

  SELECT count(*) INTO bucket_count FROM storage.buckets;
  SELECT count(*) INTO storage_policy_count
    FROM pg_policies WHERE schemaname = 'storage' AND tablename = 'objects';
  IF storage_policy_count < 12 THEN
    RAISE EXCEPTION 'expected at least 12 storage.objects policies, found %', storage_policy_count;
  END IF;

  -- Core app tables must have RLS enabled.
  SELECT string_agg(c.relname, ',') INTO without_rls
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public'
    AND c.relkind = 'r'
    AND c.relname = ANY (ARRAY[
      'users','devices','spaces','channels','channel_members','messages','files',
      'roles','role_members','invites','memberships','presence','audit_events',
      'friendships','bans','mls_welcomes','discord_webhooks'
    ])
    AND NOT c.relrowsecurity;
  IF without_rls IS NOT NULL THEN
    RAISE EXCEPTION 'RLS disabled on core tables: %', without_rls;
  END IF;

  RAISE NOTICE 'storage: buckets=%, objects policies=%', bucket_count, storage_policy_count;
END $$;

-- ── 5. Realtime publication coverage ─────────────────────────────────────────
DO $$
DECLARE
  missing text;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime') THEN
    RAISE EXCEPTION 'supabase_realtime publication missing';
  END IF;

  SELECT string_agg(tbl, ',') INTO missing
  FROM unnest(ARRAY[
    'messages','channels','channel_members','memberships','spaces',
    'roles','role_members','presence','friendships','bans','users','devices'
  ]) AS tbl
  WHERE NOT EXISTS (
    SELECT 1 FROM pg_publication_tables
    WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = tbl
  );
  IF missing IS NOT NULL THEN
    RAISE EXCEPTION 'supabase_realtime missing tables: %', missing;
  END IF;
END $$;

-- ── 6. Auth trigger ──────────────────────────────────────────────────────────
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_trigger t
    JOIN pg_class c ON c.oid = t.tgrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'auth' AND c.relname = 'users' AND t.tgname = 'on_auth_user_created'
  ) THEN
    RAISE EXCEPTION 'auth.users trigger on_auth_user_created missing';
  END IF;
END $$;

-- ── 7. Verify least-privilege grants ─────────────────────────────────────────
DO $$
DECLARE
  bad text;
  fn_count integer;
BEGIN
  SELECT count(*) INTO fn_count
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public' AND p.proname = 'create_dm_channel';
  IF fn_count <> 1 THEN
    RAISE EXCEPTION 'expected exactly one create_dm_channel overload, found %', fn_count;
  END IF;

  IF has_table_privilege('anon', 'public.messages', 'SELECT') THEN
    RAISE EXCEPTION 'anon must not have SELECT on public.messages';
  END IF;
  IF has_table_privilege('anon', 'public.spaces', 'SELECT') THEN
    RAISE EXCEPTION 'anon must not have SELECT on public.spaces';
  END IF;
  IF has_table_privilege('anon', 'public.channels', 'SELECT') THEN
    RAISE EXCEPTION 'anon must not have SELECT on public.channels';
  END IF;
  IF has_table_privilege('anon', 'public.memberships', 'SELECT') THEN
    RAISE EXCEPTION 'anon must not have SELECT on public.memberships';
  END IF;
  IF NOT has_table_privilege('anon', 'public.users', 'SELECT') THEN
    RAISE EXCEPTION 'anon needs SELECT on public.users';
  END IF;
  IF NOT has_table_privilege('anon', 'public.devices', 'SELECT') THEN
    RAISE EXCEPTION 'anon needs SELECT on public.devices';
  END IF;
  IF NOT has_table_privilege('authenticated', 'public.messages', 'SELECT') THEN
    RAISE EXCEPTION 'authenticated needs SELECT on public.messages';
  END IF;
  IF NOT has_table_privilege('service_role', 'public.messages', 'SELECT') THEN
    RAISE EXCEPTION 'service_role needs SELECT on public.messages';
  END IF;

  SELECT string_agg(t, ',') INTO bad
  FROM unnest(ARRAY['messages','channels','memberships','channel_members','spaces']) AS t
  WHERE has_table_privilege('anon', format('public.%I', t), 'SELECT');
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'anon has unexpected SELECT grants: %', bad;
  END IF;

  SELECT string_agg(p.proname, ',') INTO bad
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public' AND has_function_privilege('anon', p.oid, 'EXECUTE');
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'anon has unexpected EXECUTE grants on public routines: %', bad;
  END IF;
END $$;

-- ── 8. Verification summary ──────────────────────────────────────────────────
SELECT 'public tables' AS metric, count(*)::bigint AS value
FROM information_schema.tables
WHERE table_schema = 'public' AND table_type = 'BASE TABLE'
UNION ALL
SELECT 'public RLS policies', count(*)::bigint
FROM pg_policies WHERE schemaname = 'public'
UNION ALL
SELECT 'public routines', count(*)::bigint
FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'public' AND p.prokind = 'f'
UNION ALL
SELECT 'realtime tables', count(*)::bigint
FROM pg_publication_tables
WHERE pubname = 'supabase_realtime' AND schemaname = 'public'
UNION ALL
SELECT 'storage buckets', count(*)::bigint FROM storage.buckets
UNION ALL
SELECT 'storage object policies', count(*)::bigint
FROM pg_policies WHERE schemaname = 'storage' AND tablename = 'objects';
