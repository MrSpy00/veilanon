#!/usr/bin/env bash
# ============================================================================
# veilanon — encrypted off-Oracle backup (Postgres dump + Storage + env)
# ----------------------------------------------------------------------------
# Usage on the Oracle VM:
#   sudo infra/oracle/scripts/backup.sh
#
# Requires rclone configured with a crypt remote (e.g. wrapping Cloudflare R2
# or Backblaze B2) and BACKUP_RCLONE_REMOTE set in $SUPABASE_DIR/.env, e.g.:
#   BACKUP_RCLONE_REMOTE=r2crypt:veilanon-backups
#
# The archive contains:
#   db.dump        pg_dump custom format (no owners)
#   storage.tar.gz Supabase Storage volume (buckets/files)
#   env.txt        $SUPABASE_DIR/.env snapshot (CONTAINS SECRETS — encrypted
#                  by the rclone crypt remote before leaving the VM)
#   SHA256SUMS     checksums for restore verification
#
# Environment:
#   SUPABASE_DIR           default /opt/veilanon/supabase
#   BACKUP_RCLONE_REMOTE   overrides value from .env
#   BACKUP_RETENTION_DAYS  default 90 (delete older timestamp folders)
# ============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUPABASE_DIR="${SUPABASE_DIR:-/opt/veilanon/supabase}"

log() { printf '[backup] %s\n' "$*"; }
die() { printf '[backup] ERROR: %s\n' "$*" >&2; exit 1; }

env_value() {
    _file="$1"
    _key="$2"
    { grep "^${_key}=" "$_file" 2>/dev/null || true; } | tail -n 1 | cut -d= -f2- | tr -d '\r'
}

[ -f "$SUPABASE_DIR/docker-compose.yml" ] || die "$SUPABASE_DIR/docker-compose.yml bulunamadi"
[ -f "$SUPABASE_DIR/.env" ] || die "$SUPABASE_DIR/.env bulunamadi (bootstrap.sh calistirilmamis)"
[ -d "$SUPABASE_DIR/volumes/storage" ] || die "$SUPABASE_DIR/volumes/storage bulunamadi"
command -v rclone >/dev/null 2>&1 || die "rclone kurulu degil"
command -v docker >/dev/null 2>&1 || die "docker kurulu degil"

REMOTE="${BACKUP_RCLONE_REMOTE:-$(env_value "$SUPABASE_DIR/.env" BACKUP_RCLONE_REMOTE)}"
[ -n "$REMOTE" ] || die "BACKUP_RCLONE_REMOTE bos. .env.veilanon icine rclone crypt hedefini yazip bootstrap.sh'i tekrar calistirin (veya BACKUP_RCLONE_REMOTE=... ile bu scripti cagirin)."
case "$REMOTE" in
    *:*) ;;
    *) die "BACKUP_RCLONE_REMOTE 'remote:path' formatinda olmali (or: $REMOTE)" ;;
esac

RETENTION_DAYS="${BACKUP_RETENTION_DAYS:-$(env_value "$SUPABASE_DIR/.env" BACKUP_RETENTION_DAYS)}"
RETENTION_DAYS="${RETENTION_DAYS:-90}"

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
REMOTE_BASE="${REMOTE%/}"
TARGET="${REMOTE_BASE}/${STAMP}"

umask 077
WORK="$(mktemp -d /tmp/veilanon-backup.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

cd "$SUPABASE_DIR"

log "Postgres dump aliniyor (custom format, --no-owner)"
docker compose exec -T db pg_dump -U postgres --no-owner --format=custom postgres \
    > "$WORK/db.dump"
[ -s "$WORK/db.dump" ] || die "db.dump bos — pg_dump basarisiz"

log "Storage volume arsivleniyor"
tar -czf "$WORK/storage.tar.gz" -C "$SUPABASE_DIR/volumes" storage

log "Ortam dosyasi snapshot'i ekleniyor (rclone crypt ile sifrelenecek)"
cp "$SUPABASE_DIR/.env" "$WORK/env.txt"
chmod 600 "$WORK/env.txt"

(
    cd "$WORK"
    sha256sum db.dump storage.tar.gz env.txt > SHA256SUMS
)

log "Yedek hedefe kopyalaniyor: $TARGET"
rclone copy "$WORK" "$TARGET"

log "Uzak hedefte dosyalar dogrulaniyor"
rclone lsf "$TARGET"

log "Retention: ${RETENTION_DAYS} gunden eski yedekler siliniyor (varsa)"
if rclone delete --min-age "${RETENTION_DAYS}d" "$REMOTE_BASE" >/dev/null 2>&1; then
    log "Retention tamam"
else
    log "UYARI: retention adimi atlandi (hedef/izin kontrol edin)"
fi

log "Yedek tamamlandi: $TARGET"
