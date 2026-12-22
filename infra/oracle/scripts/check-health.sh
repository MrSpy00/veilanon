#!/usr/bin/env bash
# ============================================================================
# veilanon — health & resource check for the Oracle self-hosted stack
# ----------------------------------------------------------------------------
# Usage:
#   sudo infra/oracle/scripts/check-health.sh          # quick check
#   sudo infra/oracle/scripts/check-health.sh --full   # + smoke_test.py
#
# Environment:
#   SUPABASE_DIR  default /opt/veilanon/supabase
# ============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUPABASE_DIR="${SUPABASE_DIR:-/opt/veilanon/supabase}"
FULL=0
[ "${1:-}" = "--full" ] && FULL=1

die() { printf '[health] ERROR: %s\n' "$*" >&2; exit 1; }
log() { printf '[health] %s\n' "$*"; }

env_value() {
    _file="$1"
    _key="$2"
    { grep "^${_key}=" "$_file" 2>/dev/null || true; } | tail -n 1 | cut -d= -f2- | tr -d '\r'
}

[ -f "$SUPABASE_DIR/docker-compose.yml" ] || die "$SUPABASE_DIR/docker-compose.yml bulunamadi"
cd "$SUPABASE_DIR"

log "Container durumu"
docker compose ps

API_BASE="$(env_value "$SUPABASE_DIR/.env" API_EXTERNAL_URL)"
[ -n "$API_BASE" ] || API_BASE="$(env_value "$SUPABASE_DIR/.env" SUPABASE_PUBLIC_URL)/auth/v1"
HEALTH_URL="${API_BASE%/}/health"

log "Auth health: $HEALTH_URL"
curl -fsS --max-time 15 "$HEALTH_URL" >/dev/null
log "Auth health OK"

log "Disk kullanimi"
df -P / | awk 'NR==1 || NR==2 {print}'
disk_pct="$(df -P / | awk 'NR==2 {gsub("%","",$5); print $5}')"
if [ "${disk_pct:-0}" -ge 80 ]; then
    log "UYARI: disk kullanimi %${disk_pct} (>=80%). Log/tar/imaj temizligi gerekebilir."
fi

log "Bellek"
free -h
mem_avail_mb="$(free -m | awk '/^Mem:/ {print $7}')"
if [ "${mem_avail_mb:-9999}" -lt 512 ]; then
    log "UYARI: kullanilabilir RAM ${mem_avail_mb} MB (<512 MB). Container'lari ve swap'i kontrol edin."
fi

log "Dinlenen public portlar (80/443 beklenir; 5432/6543/8000 gorunmemeli)"
if command -v ss >/dev/null 2>&1; then
    ss -tlnp 2>/dev/null | grep -E ':(80|443|8000|5432|6543)\b' || true
else
    log "ss bulunamadi (iproute2 kurulu degil)"
fi

if [ "$FULL" = "1" ]; then
    log "Smoke test calistiriliyor"
    python3 "$SCRIPT_DIR/smoke_test.py" --supabase-dir "$SUPABASE_DIR"
fi

log "Saglik kontrolu tamamlandi"
