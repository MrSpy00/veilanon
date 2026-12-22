#!/usr/bin/env bash
# ============================================================================
# veilanon — restore drill (non-destructive)
# ----------------------------------------------------------------------------
# Downloads the newest off-Oracle backup, verifies checksums, restores it into
# a throwaway database `veilanon_restore_drill` on the same Postgres instance,
# checks schema/RLS/storage/publication counts, inspects the Storage archive,
# then drops the drill database. The live `postgres` database is never touched.
#
# Usage on the Oracle VM:
#   sudo infra/oracle/scripts/restore-drill.sh
#
# Environment:
#   SUPABASE_DIR           default /opt/veilanon/supabase
#   BACKUP_RCLONE_REMOTE   overrides value from .env
# ============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUPABASE_DIR="${SUPABASE_DIR:-/opt/veilanon/supabase}"
DRILL_DB="veilanon_restore_drill"

log() { printf '[restore-drill] %s\n' "$*"; }
die() { printf '[restore-drill] ERROR: %s\n' "$*" >&2; exit 1; }

env_value() {
    _file="$1"
    _key="$2"
    { grep "^${_key}=" "$_file" 2>/dev/null || true; } | tail -n 1 | cut -d= -f2- | tr -d '\r'
}

[ -f "$SUPABASE_DIR/docker-compose.yml" ] || die "$SUPABASE_DIR/docker-compose.yml bulunamadi"
[ -f "$SUPABASE_DIR/.env" ] || die "$SUPABASE_DIR/.env bulunamadi"
command -v rclone >/dev/null 2>&1 || die "rclone kurulu degil"
command -v docker >/dev/null 2>&1 || die "docker kurulu degil"

REMOTE="${BACKUP_RCLONE_REMOTE:-$(env_value "$SUPABASE_DIR/.env" BACKUP_RCLONE_REMOTE)}"
[ -n "$REMOTE" ] || die "BACKUP_RCLONE_REMOTE bos"
REMOTE_BASE="${REMOTE%/}"

cd "$SUPABASE_DIR"

psql_exec() {
    docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d postgres "$@"
}

psql_drill() {
    docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d "$DRILL_DB" "$@"
}

umask 077
WORK="$(mktemp -d /tmp/veilanon-restore-drill.XXXXXX)"

cleanup() {
    psql_exec -q -c "DROP DATABASE IF EXISTS ${DRILL_DB} WITH (FORCE)" >/dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap cleanup EXIT

log "En son yedek araniyor: $REMOTE_BASE"
LATEST="$(rclone lsf --dirs-only "$REMOTE_BASE/" 2>/dev/null | sort | tail -n 1 | tr -d '\r')"
LATEST="${LATEST%/}"
[ -n "$LATEST" ] || die "Uzak hedefte timestamp klasoru bulunamadi"

log "Yedek indiriliyor: $LATEST"
rclone copy "$REMOTE_BASE/$LATEST" "$WORK"
for f in db.dump storage.tar.gz env.txt SHA256SUMS; do
    [ -s "$WORK/$f" ] || die "Yedek dosyasi eksik/bos: $f"
done

log "SHA256 dogrulaniyor"
( cd "$WORK" && sha256sum -c SHA256SUMS )

log "Drill veritabani olusturuluyor: $DRILL_DB"
psql_exec -q -c "DROP DATABASE IF EXISTS ${DRILL_DB} WITH (FORCE)"
psql_exec -q -c "CREATE DATABASE ${DRILL_DB}"

log "pg_restore calistiriliyor (--no-owner --exit-on-error)"
docker compose exec -T db pg_restore -U postgres --no-owner --exit-on-error \
    -d "$DRILL_DB" < "$WORK/db.dump"

log "Restore edilen sema dogrulaniyor"
psql_drill -tAc "
SELECT 'tables='||count(*) FROM information_schema.tables
  WHERE table_schema='public' AND table_type='BASE TABLE';
SELECT 'rls_enabled='||count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
  WHERE n.nspname='public' AND c.relkind='r' AND c.relrowsecurity;
SELECT 'policies='||count(*) FROM pg_policies WHERE schemaname='public';
SELECT 'realtime_tables='||count(*) FROM pg_publication_tables
  WHERE pubname='supabase_realtime' AND schemaname='public';
SELECT 'storage_buckets='||count(*) FROM storage.buckets;
"

for table in users devices spaces channels channel_members messages memberships; do
    psql_drill -tAc "SELECT '${table}='||count(*) FROM public.${table}" >/dev/null
done

DRILL_RESULT="$(psql_drill -tAc "
SELECT
  (SELECT count(*) FROM information_schema.tables WHERE table_schema='public' AND table_type='BASE TABLE') AS tables,
  (SELECT count(*) FROM pg_policies WHERE schemaname='public') AS policies,
  (SELECT count(*) FROM pg_publication_tables WHERE pubname='supabase_realtime' AND schemaname='public') AS pub_tables,
  (SELECT count(*) FROM storage.buckets) AS buckets;
" | tr -d '\r')"
log "Drill DB metrikleri (tables|policies|pub_tables|buckets): $DRILL_RESULT"

tables="$(printf '%s' "$DRILL_RESULT" | cut -d'|' -f1)"
policies="$(printf '%s' "$DRILL_RESULT" | cut -d'|' -f2)"
pub_tables="$(printf '%s' "$DRILL_RESULT" | cut -d'|' -f3)"
buckets="$(printf '%s' "$DRILL_RESULT" | cut -d'|' -f4)"
[ "${tables:-0}" -ge 15 ] || die "Beklenen public tablo sayisi bulunamadi (tables=$tables)"
[ "${policies:-0}" -gt 0 ] || die "RLS policy'leri restore edilmemis"
[ "${pub_tables:-0}" -gt 0 ] || die "supabase_realtime publication tablolari restore edilmemis"
[ "${buckets:-0}" -ge 3 ] || die "storage.buckets eksik (buckets=$buckets)"

log "Storage arsivi dogrulaniyor"
tar -tzf "$WORK/storage.tar.gz" >/dev/null
STORAGE_ENTRIES="$(tar -tzf "$WORK/storage.tar.gz" | wc -l | tr -d ' ')"
log "storage.tar.gz entry sayisi: $STORAGE_ENTRIES"

log "Drill tamamlandi — canli veritabani etkilenmedi."
