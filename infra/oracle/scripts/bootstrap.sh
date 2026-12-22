#!/usr/bin/env bash
# ============================================================================
# veilanon — Oracle Cloud Always Free bootstrap for self-hosted Supabase
# ----------------------------------------------------------------------------
# Run on a fresh Ubuntu 24.04 aarch64 A1.Flex VM (2 OCPU / 12 GB RAM) as root:
#
#   sudo infra/oracle/scripts/bootstrap.sh
#
# What it does:
#   1. Installs OS packages + baseline hardening (SSH key-only, fail2ban,
#      chrony, unattended-upgrades, iptables 80/443 persist).
#   2. Installs Docker Engine + Compose plugin when missing (log rotation on).
#   3. Creates a 4 GB swap file if the VM has no swap.
#   4. Sparse-clones supabase/supabase at the pinned self-hosted tag and copies
#      its docker/ tree into $SUPABASE_DIR (default /opt/veilanon/supabase).
#   5. Installs the veilanon compose override and Caddyfile.
#   6. Copies the deliver-message + livekit-token Edge Functions into the stack.
#   7. Generates all Supabase secrets locally (upstream utils scripts) and
#      merges infra/oracle/.env.veilanon overrides into $SUPABASE_DIR/.env.
#   8. Pulls images and starts the stack with `docker compose up -d --wait`.
#
# Secrets are generated on the server and never printed. Database migrations
# are applied separately by scripts/migrate.sh.
#
# Environment overrides:
#   SUPABASE_DIR   default /opt/veilanon/supabase
#   SUPABASE_REF   default self-hosted/v0.8.7
#   VEILANON_ENV_FILE  default <repo>/infra/oracle/.env.veilanon
#   SKIP_UP=1      prepare files only (do not pull/start containers)
# ============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$INFRA_DIR/../.." && pwd)"

SUPABASE_DIR="${SUPABASE_DIR:-/opt/veilanon/supabase}"
SUPABASE_REF="${SUPABASE_REF:-self-hosted/v0.8.7}"
SUPABASE_REPO_URL="${SUPABASE_REPO_URL:-https://github.com/supabase/supabase.git}"
ENV_FILE="${VEILANON_ENV_FILE:-$INFRA_DIR/.env.veilanon}"
SKIP_UP="${SKIP_UP:-0}"

log() { printf '[bootstrap] %s\n' "$*"; }
die() { printf '[bootstrap] ERROR: %s\n' "$*" >&2; exit 1; }

if [ "$(id -u)" -ne 0 ]; then
    die "Bu script root/sudo gerektirir: sudo infra/oracle/scripts/bootstrap.sh"
fi

if [ ! -f "$ENV_FILE" ]; then
    die "$ENV_FILE bulunamadi. Once 'cp infra/oracle/.env.veilanon.example infra/oracle/.env.veilanon' yapip LIVEKIT_* degerlerini doldurun."
fi

# ── 1. Validate the server env file (fail fast before touching the system) ──
require_value() {
    _key="$1"
    _placeholder_re="$2"
    _value="$(grep "^${_key}=" "$ENV_FILE" | tail -n 1 | cut -d= -f2- | tr -d '\r' || true)"
    if [ -z "$_value" ]; then
        die "$_key bos. $ENV_FILE dosyasini doldurun."
    fi
    if printf '%s' "$_value" | grep -Eq "$_placeholder_re"; then
        die "$_key hala placeholder degeri iceriyor ($ENV_FILE)."
    fi
}
require_value "LIVEKIT_URL" "^wss://your-livekit-cloud-host\.livekit\.cloud$"
require_value "LIVEKIT_API_KEY" "^replace-me$"
require_value "LIVEKIT_API_SECRET" "^replace-me$"
require_value "PROXY_DOMAIN" "^your-domain\.example\.com$"

if ! grep -q '^BACKUP_RCLONE_REMOTE=.' "$ENV_FILE"; then
    log "UYARI: BACKUP_RCLONE_REMOTE bos. Yedekleme icin .env.veilanon icine rclone crypt hedefini ekleyin."
fi

# ── 2. OS packages + baseline hardening ──────────────────────────────────────
export DEBIAN_FRONTEND=noninteractive
log "OS paketleri kuruluyor"
# Non-interactive debconf defaults for packages that normally prompt.
debconf-set-selections <<'EOF' || true
iptables-persistent iptables-persistent/autosave_v4 boolean true
iptables-persistent iptables-persistent/autosave_v6 boolean false
unattended-upgrades unattended-upgrades/enable_auto_updates boolean true
EOF
apt-get update -y
apt-get install -y --no-install-recommends \
    git curl openssl jq ca-certificates python3 \
    unattended-upgrades fail2ban chrony iptables iptables-persistent
if ! command -v rclone >/dev/null 2>&1; then
    apt-get install -y --no-install-recommends rclone || \
        log "UYARI: rclone apt ile kurulamadi; yedekler icin sonradan kurun (https://rclone.org/install/)."
fi

# SSH: key-only login, no root password login (Oracle images ship key auth).
# Name sorts before cloud-init drop-ins (50-cloud-init.conf, 60-*) so sshd's
# first-match-wins rule cannot be overridden by the image defaults.
log "SSH hardening + fail2ban + chrony + unattended-upgrades"
mkdir -p /etc/ssh/sshd_config.d
cat > /etc/ssh/sshd_config.d/00-veilanon-hardening.conf <<'SSHD_EOF'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
PubkeyAuthentication yes
SSHD_EOF
if command -v sshd >/dev/null 2>&1 && sshd -t; then
    systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true
else
    log "UYARI: sshd -t basarisiz; SSH hardening drop-in kaldiriliyor"
    rm -f /etc/ssh/sshd_config.d/00-veilanon-hardening.conf
fi
systemctl enable --now chrony 2>/dev/null || true
systemctl enable --now fail2ban 2>/dev/null || true
dpkg-reconfigure -f noninteractive unattended-upgrades >/dev/null 2>&1 || true
systemctl enable --now unattended-upgrades.service 2>/dev/null || true

# Oracle Ubuntu images ship iptables rules rejecting inbound traffic other than
# SSH. Allow HTTP/HTTPS (TCP + QUIC UDP) before the reject rule and persist.
# This runs before Docker is installed/started on a fresh VM so rules.v4 stays
# clean of Docker-managed chains.
log "Host firewall: 80/tcp, 443/tcp, 443/udp izinleri"
firewall_changed=0
add_input_rule() {
    if ! iptables -C INPUT "$@" 2>/dev/null; then
        iptables -I INPUT 1 "$@"
        firewall_changed=1
    fi
}
add_input_rule -p tcp --dport 80 -m conntrack --ctstate NEW -j ACCEPT
add_input_rule -p tcp --dport 443 -m conntrack --ctstate NEW -j ACCEPT
add_input_rule -p udp --dport 443 -m conntrack --ctstate NEW -j ACCEPT
if [ "$firewall_changed" = "1" ] || [ ! -f /etc/iptables/rules.v4 ]; then
    mkdir -p /etc/iptables
    if command -v netfilter-persistent >/dev/null 2>&1; then
        netfilter-persistent save >/dev/null 2>&1 || iptables-save > /etc/iptables/rules.v4
    else
        iptables-save > /etc/iptables/rules.v4
    fi
fi
systemctl enable netfilter-persistent 2>/dev/null || true

# ── 3. Docker Engine + Compose plugin ────────────────────────────────────────
if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
    log "Docker Engine + Compose plugin kuruluyor"
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
    # shellcheck disable=SC1091
    . /etc/os-release
    arch="$(dpkg --print-architecture)"
    printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu %s stable\n' \
        "$arch" "${VERSION_CODENAME}" > /etc/apt/sources.list.d/docker.list
    apt-get update -y
    apt-get install -y --no-install-recommends \
        docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi

# Global Docker log rotation (daemon default); merge into an existing daemon.json
mkdir -p /etc/docker
docker_cfg_before="$(sha256sum /etc/docker/daemon.json 2>/dev/null | awk '{print $1}' || true)"
python3 - <<'PY'
import json
import pathlib

path = pathlib.Path("/etc/docker/daemon.json")
cfg = {}
if path.exists():
    try:
        loaded = json.loads(path.read_text(encoding="utf-8"))
        if isinstance(loaded, dict):
            cfg = loaded
    except Exception:
        cfg = {}
cfg.setdefault("log-driver", "json-file")
opts = cfg.get("log-opts")
if not isinstance(opts, dict):
    opts = {}
opts.setdefault("max-size", "10m")
opts.setdefault("max-file", "3")
cfg["log-opts"] = opts
path.write_text(json.dumps(cfg, indent=2) + "\n", encoding="utf-8")
PY
docker_cfg_after="$(sha256sum /etc/docker/daemon.json 2>/dev/null | awk '{print $1}' || true)"
if [ "$docker_cfg_before" != "$docker_cfg_after" ] || ! docker info >/dev/null 2>&1; then
    systemctl restart docker
fi
systemctl enable --now docker
if id ubuntu >/dev/null 2>&1; then
    usermod -aG docker ubuntu
fi

# ── 4. Swap (4 GB) if none exists ────────────────────────────────────────────
if ! swapon --show | grep -q . && [ ! -f /swapfile ]; then
    log "4 GB swap olusturuluyor"
    if ! fallocate -l 4G /swapfile 2>/dev/null; then
        dd if=/dev/zero of=/swapfile bs=1M count=4096 status=none
    fi
    chmod 600 /swapfile
    mkswap /swapfile >/dev/null
    swapon /swapfile
    grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

# ── 5. Fetch upstream Supabase self-hosted docker/ tree ──────────────────────
mkdir -p "$SUPABASE_DIR"
if [ ! -f "$SUPABASE_DIR/docker-compose.yml" ]; then
    work="$(mktemp -d)"
    trap 'rm -rf "$work"' EXIT
    log "supabase/supabase $SUPABASE_REF kaynagi indiriliyor (sparse: docker/)"
    git clone --filter=blob:none --no-checkout --depth=1 --quiet \
        --branch "$SUPABASE_REF" "$SUPABASE_REPO_URL" "$work/supabase"
    (
        cd "$work/supabase"
        git sparse-checkout init --cone
        git sparse-checkout set docker
        git checkout --quiet
    )
    cp -a "$work/supabase/docker/." "$SUPABASE_DIR/"
    rm -rf "$work"
    trap - EXIT
else
    log "Mevcut $SUPABASE_DIR kullaniliyor (docker-compose.yml bulundu)"
fi

# ── 6. veilanon override files ───────────────────────────────────────────────
log "veilanon compose override + Caddyfile kopyalaniyor"
install -m 0644 "$INFRA_DIR/docker-compose.veilanon.yml" \
    "$SUPABASE_DIR/docker-compose.veilanon.yml"
mkdir -p "$SUPABASE_DIR/volumes/proxy/caddy"
install -m 0644 "$INFRA_DIR/Caddyfile" \
    "$SUPABASE_DIR/volumes/proxy/caddy/Caddyfile"

# ── 7. Secrets + .env ────────────────────────────────────────────────────────
cd "$SUPABASE_DIR"
if [ ! -f .env ]; then
    cp .env.example .env
    chmod 600 .env
fi

jwt_secret="$(grep '^JWT_SECRET=' .env | tail -n 1 | cut -d= -f2- | tr -d '\r' || true)"
needs_generate=0
case "$jwt_secret" in
    ""|your-*) needs_generate=1 ;;
esac
if [ "$needs_generate" = "1" ]; then
    log "Supabase secret'lari uretiliyor (utils/generate-keys.sh)"
    sh utils/generate-keys.sh --update-env >/dev/null
fi

jwt_jwks="$(grep '^JWT_JWKS=' .env | tail -n 1 | cut -d= -f2- | tr -d '\r' || true)"
if [ -z "$jwt_jwks" ]; then
    log "Asimetrik JWT anahtarlari + opaque API key'ler uretiliyor (utils/add-new-auth-keys.sh)"
    sh utils/add-new-auth-keys.sh --update-env >/dev/null
fi
rm -f .env.old .env.tmp

log "veilanon override degerleri .env icine isleniyor"
python3 "$SCRIPT_DIR/env_update.py" .env "$ENV_FILE"
rm -f .env.old .env.tmp
chmod 600 .env

# ── 8. Edge Functions ────────────────────────────────────────────────────────
for fn in deliver-message livekit-token; do
    src="$REPO_ROOT/supabase/functions/$fn"
    [ -d "$src" ] || die "Edge Function bulunamadi: $src"
    dst="$SUPABASE_DIR/volumes/functions/$fn"
    rm -rf "$dst"
    cp -a "$src" "$dst"
    log "Edge Function kopyalandi: $fn"
done

# ── 9. Version stamp ─────────────────────────────────────────────────────────
printf '%s\n' "$SUPABASE_REF" > "$SUPABASE_DIR/.supabase-version"

# ── 10. Validate compose config + start ──────────────────────────────────────
log "docker compose config dogrulaniyor"
docker compose config --quiet
configured_services="$(docker compose config --services)"
for svc in api-gw auth rest realtime storage functions db supavisor caddy studio; do
    printf '%s\n' "$configured_services" | grep -qx "$svc" || \
        die "compose katmanlari eksik: '$svc' servisi gorunmuyor (COMPOSE_FILE=$SUPABASE_DIR/.env icindeki uc katmanli liste mi?)"
done

if [ "$SKIP_UP" = "1" ]; then
    log "SKIP_UP=1: container'lar baslatilmadi."
else
    log "Imajlar cekiliyor (ilk kurulumda birkac dakika surebilir)"
    docker compose pull
    log "Stack baslatiliyor"
    docker compose up -d --wait
    docker compose ps
fi

cat <<EOF

[bootstrap] Tamamlandi.
  Supabase dizini : $SUPABASE_DIR
  Surum            : $SUPABASE_REF

Sonraki adimlar:
  1. /etc/hosts veya .env.veilanon icindeki PROXY_DOMAIN'in VM public IP'sine
     cozumlendigini dogrulayin (DNS A kaydi: api.veilanon.com).
  2. Migration'lari uygulayin:
       sudo $SCRIPT_DIR/migrate.sh
  3. Saglik + smoke test:
       sudo $SCRIPT_DIR/check-health.sh --full
  4. Yedekleme icin .env.veilanon icine BACKUP_RCLONE_REMOTE yazip
       sudo $SCRIPT_DIR/backup.sh
     ve restore provasi:
       sudo $SCRIPT_DIR/restore-drill.sh
EOF
