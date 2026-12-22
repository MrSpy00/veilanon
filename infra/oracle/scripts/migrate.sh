#!/usr/bin/env bash
# ============================================================================
# veilanon — apply control-plane migrations to the self-hosted Postgres
# ----------------------------------------------------------------------------
# Usage (on the Oracle VM, from the repo):
#   sudo infra/oracle/scripts/migrate.sh
#
# Safety:
#   * Refuses to run if public.users already exists unless FORCE=1.
#     (Fresh-install only; existing cloud data is not migrated.)
#   * Applies infra/oracle/sql/00-selfhost-pre.sql, then every file in
#     supabase/migrations/*.sql in lexical order, then
#     infra/oracle/sql/99-selfhost-post.sql.
#   * Stops on the first SQL error (ON_ERROR_STOP=1).
#
# Environment:
#   SUPABASE_DIR  default /opt/veilanon/supabase
#   FORCE=1       re-run even if public.users exists (not a clean-up tool)
# ============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$INFRA_DIR/../.." && pwd)"

SUPABASE_DIR="${SUPABASE_DIR:-/opt/veilanon/supabase}"
FORCE="${FORCE:-0}"

die() { printf '[migrate] ERROR: %s\n' "$*" >&2; exit 1; }
log() { printf '[migrate] %s\n' "$*"; }

[ -f "$SUPABASE_DIR/docker-compose.yml" ] || die "$SUPABASE_DIR/docker-compose.yml bulunamadi (once bootstrap.sh)"
[ -d "$REPO_ROOT/supabase/migrations" ] || die "migration dizini bulunamadi: $REPO_ROOT/supabase/migrations"
[ -f "$INFRA_DIR/sql/00-selfhost-pre.sql" ] || die "pre SQL bulunamadi"
[ -f "$INFRA_DIR/sql/99-selfhost-post.sql" ] || die "post SQL bulunamadi"

cd "$SUPABASE_DIR"

psql_exec() {
    docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d postgres "$@"
}

# ── 1. Wait for Postgres + auth/storage bootstrap schemas ────────────────────
log "db container hazir olmasi bekleniyor"
ready=0
for _ in $(seq 1 60); do
    if docker compose exec -T db pg_isready -U postgres -h localhost >/dev/null 2>&1; then
        ready=1
        break
    fi
    sleep 2
done
[ "$ready" = "1" ] || die "Postgres 120 saniye icinde hazir olmadi (docker compose ps / logs db)"

log "auth + storage semalari bekleniyor (GoTrue/Storage bootstrap)"
schemas_ready=0
for _ in $(seq 1 60); do
    status="$(docker compose exec -T db psql -U postgres -d postgres -tAc \
        "SELECT (to_regclass('auth.users') IS NOT NULL AND to_regclass('storage.objects') IS NOT NULL AND to_regclass('storage.buckets') IS NOT NULL)" \
        2>/dev/null | tr -d '\r' || true)"
    if [ "$status" = "t" ]; then
        schemas_ready=1
        break
    fi
    sleep 2
done
[ "$schemas_ready" = "1" ] || die "auth.users / storage.objects bulunamadi: auth ve storage servislerinin saglikli oldugunu kontrol edin (docker compose ps)"

# ── 2. Idempotency guard: fresh install only ─────────────────────────────────
existing="$(psql_exec -tAc "SELECT to_regclass('public.users') IS NOT NULL" | tr -d '\r')"
if [ "$existing" = "t" ]; then
    if [ "$FORCE" != "1" ]; then
        die "public.users zaten mevcut. Bu script temiz kurulum icindir; tekrar calistirmak icin FORCE=1 verin (veri kaybi riskine dikkat)."
    fi
    log "UYARI: FORCE=1 — public.users mevcut, migration'lar yeniden uygulanacak"
fi

# ── 3. Pre-flight SQL ────────────────────────────────────────────────────────
log "pre-flight kontrolleri (00-selfhost-pre.sql)"
psql_exec -q -f - < "$INFRA_DIR/sql/00-selfhost-pre.sql"

# ── 4. Application migrations (lexical order) ────────────────────────────────
shopt -s nullglob
migrations=("$REPO_ROOT"/supabase/migrations/*.sql)
shopt -u nullglob
[ "${#migrations[@]}" -gt 0 ] || die "supabase/migrations icinde .sql dosyasi yok"

total="${#migrations[@]}"
i=0
for file in "${migrations[@]}"; do
    i=$((i + 1))
    log "[$i/$total] $(basename "$file")"
    psql_exec -q -f - < "$file"
done

# ── 5. Post-migration hardening + verification ───────────────────────────────
log "post-flight hardening ve dogrulama (99-selfhost-post.sql)"
psql_exec -f - < "$INFRA_DIR/sql/99-selfhost-post.sql"

log "Migration tamamlandi ($total dosya uygulandi)."
