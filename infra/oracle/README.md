# veilanon — Oracle Cloud Always Free self-hosted Supabase

Bu dizin, veilanon'un Supabase backend'ini **Oracle Cloud Always Free** üzerinde
tek bir A1 VM'de self-hosted Supabase (`self-hosted/v0.8.7`) olarak çalıştırmak
için gereken compose override'ları, Caddyfile'ı, SQL kontrol dosyalarını,
operasyon script'lerini ve bu runbook'u içerir.

> **Kapsam:** Ücretsiz Oracle hesabı, **PAYG'ye yükseltmeden** (kart eklemeden)
> Always Free kalacak şekilde tasarlandı. LiveKit Cloud Build ücretsiz planı
> korunur; statik site `veilanon.com` Vercel'de kalır, yalnızca
> `api.veilanon.com` Oracle VM'e yönlenir. Mevcut Supabase Cloud verisi
> taşınmaz (temiz kurulum); eski proje 30 gün salt-okunur/arşiv olarak kalır.

## 1. Mimari ve maliyet sınırları

```
İnternet ──443/80──► Oracle A1.Flex VM (Ubuntu 24.04, 2 OCPU / 12 GB RAM, 150 GB boot)
                        └─ Caddy (Let's Encrypt; 80/443 + 443/udp)
                            ├─ /auth/v1, /rest/v1, /graphql/v1, /realtime/v1,
                            │  /storage/v1, /functions/v1 ... ──► api-gw:8000
                            │     ├─ auth (GoTrue) / rest (PostgREST) / realtime
                            │     ├─ storage + imgproxy / meta / functions (edge-runtime)
                            │     └─ db (Postgres 17) + supavisor (iç ağda)
                            └─ diğer yollar ──► Studio (HTTP Basic Auth)
```

* **Oracle Always Free sınırı:** A1 için 1500 OCPU-saat + 9000 GB-saat/ay
  (tam zamanlı 2 OCPU / 12 GB'a denk), 200 GB blok depolama, 10 TB/ay çıkış.
  VM: `VM.Standard.A1.Flex`, 2 OCPU, 12 GB RAM, Ubuntu 24.04 (aarch64),
  boot volume **150 GB** (200 GB'ın altında). Başka ücretli kaynak açmayın.
* **Ağ:** Yalnızca 22 (kendi IP'nizden), 80/TCP, 443/TCP ve 443/UDP açık olsun.
  `5432`, `6543` (Supavisor) ve `8000` (api-gw) host'a **publish edilmez**
  (`infra/oracle/docker-compose.veilanon.yml` `ports: !reset []`).
* **LiveKit:** Cloud Build ücretsiz planı (5.000 dk/ay, 50 GB/ay, 100 eşzamanlı)
  kullanılmaya devam eder. LiveKit API secret **yalnızca sunucudaki
  `livekit-token` Edge Function ortamındadır**; masaüstü istemciye gömülmez.
* **Yedek:** Oracle dışına (Cloudflare R2 veya Backblaze B2 üzerinde `rclone
  crypt`) şifreli olarak gider. Oracle Object Storage tek yedek hedefi değildir.
* **Docker Compose katmanları:**
  `docker-compose.yml` (upstream v0.8.7) → `docker-compose.caddy.yml` (upstream
  Caddy) → `docker-compose.veilanon.yml` (bu dizin: bellek limitleri, log
  rotation, port reset'leri, edge functions LiveKit env).

### Riskler ve önlemler

* **A1 kapasite yetersizliği ("Out of host capacity"):** Always Free A1
  instance'ları bölgesel kapasiteye bağlıdır. Hesap açarken home region'ı
  **Frankfurt** (alternatif: Milan, Paris) seçin. Capacity hatası alırsanız
  farklı availability domain / saatlerde tekrar deneyin; **PAYG'ye
  yükseltmeyin**. Ev hesap bölgesi sonradan değiştirilemez.
* **Always Free idle reclamation:** Oracle, 7 günlük 95. persentil CPU < %20,
  ağ < %20 **ve** A1 bellek kullanımı < %20 ise instance'ı geri alabilir.
  12 GB için bellek eşiği ≈ 2.4 GB; hafif yüklü Supabase yığını bunun altında
  kalabilir. Bu yüzden kurulumdan sonra `free -m` ile ölçün: sürekli kullanılan
  bellek 3 GB'ın altındaysa opsiyonel bellek ballast servisini etkinleştirin
  (`memory-keepalive.py`, varsayılan 3 GB anonymous buffer; CPU/ağ yükü
  üretmez, Always Free RAM sınırı içindedir). VM'i kapatmayın.

  ```bash
  # Sadece bellek kullanımı eşiğin altındaysa gerekli:
  sudo tee /etc/systemd/system/veilanon-memory-keepalive.service >/dev/null <<'EOF'
  [Unit]
  Description=veilanon Oracle idle-memory ballast (3 GB)
  After=multi-user.target

  [Service]
  Type=simple
  ExecStart=/usr/bin/python3 /opt/veilanon/repo/infra/oracle/scripts/memory-keepalive.py --mb 3072
  Restart=always
  RestartSec=5

  [Install]
  WantedBy=multi-user.target
  EOF
  sudo systemctl daemon-reload
  sudo systemctl enable --now veilanon-memory-keepalive.service
  free -m
  ```
* **Port 25 kapalı:** Oracle Always Free outbound TCP 25 engellidir. Uygulama
  e-posta göndermez; GoTrue `ENABLE_EMAIL_AUTOCONFIRM=true` ile çalışır,
  SMTP placeholder değerleridir.
* **Secret sızıntısı:** `.env` ve `.env.veilanon` asla commit/sohbet/issue'ya
  girmez; sunucuda `chmod 600`. Yedeklerdeki `env.txt` secret içerir, `rclone
  crypt` zorunludur.

## 2. Ön koşullar

1. Oracle Cloud hesabı (Always Free; kredi kartı eklenmez).
2. `veilanon.com` DNS yönetimine erişim (A kaydı eklemek için).
3. LiveKit Cloud projesinden `LIVEKIT_URL` (`wss://<proje>.livekit.cloud`),
   `LIVEKIT_API_KEY`, `LIVEKIT_API_SECRET`.
4. R2 veya B2'de özel bir bucket + rclone erişim bilgileri (yedek için).

## 3. Oracle VM oluşturma

1. Oracle Console → **Compute → Instances → Create instance**.
2. **Name:** `veilanon-api`. **Compartment:** kişisel compartment.
3. **Placement / Image:** Ubuntu 24.04 (aarch64) — `Canonical Ubuntu 24.04`.
4. **Shape:** `VM.Standard.A1.Flex`, **2 OCPU**, **12 GB memory** (Always Free
   kapsamının tamamı).
5. **Boot volume:** Custom → **150 GB** (default 50 GB yerine; 200 GB toplam
   bloğun altında). Daha sonra büyütmek default'ta mümkündür; oluştururken
   seçmek en temizidir.
6. **Networking:** Yeni VCN + public subnet; public IPv4 ata.
7. **SSH keys:** kendi public key'inizi yükleyin; parola girişi kapalı olsun.
8. Oluştuktan sonra **public IP** adresini not alın.

### VCN Security List / NSG (ingress)

| Kaynak | Port | Protokol | Açıklama |
|---|---|---|---|
| Kendi IP'niz (`/32`) | 22 | TCP | SSH |
| `0.0.0.0/0` | 80 | TCP | Let's Encrypt HTTP-01 + HTTPS redirect |
| `0.0.0.0/0` | 443 | TCP | Caddy HTTPS |
| `0.0.0.0/0` | 443 | UDP | HTTP/3 (Caddy) |

Egress default (all) yeterlidir. `5432`, `6543`, `8000` için kural **açmayın**.

### İlk SSH

```bash
ssh -i ~/.ssh/oracle_veilanon.key ubuntu@<VM_PUBLIC_IP>

sudo timedatectl set-timezone Europe/Istanbul
```

Temel güvenlik bootstrap tarafından uygulanır (ayrıntı için bölüm 6):
SSH parola/root girişi kapatılır (yalnızca anahtar, `ubuntu` kullanıcısı
kullanılabilir olmalı — `sudo` öncesi anahtarla girişinizi doğrulayın),
`fail2ban`, `chrony`, `unattended-upgrades` kurulur ve host iptables
kurallarına 80/TCP, 443/TCP, 443/UDP izinleri eklenip kalıcı kaydedilir
(Oracle Ubuntu imajları SSH dışındaki INPUT trafiğini reddeder).
Security List kuralları yine de gereklidir; bootstrap VCN kurallarını
değiştirmez.

## 4. DNS kaydı

DNS sağlayıcınızda:

* **Tür:** `A`, **Ad:** `api`, **Değer:** `<VM_PUBLIC_IP>`, **TTL:** 300.
* Cloudflare kullanıyorsanız Caddy HTTP-01 challenge'ı için başlangıçta
  **Proxy: DNS only (gri bulut)** bırakın; sertifika alındıktan sonra proxy
  kullanacaksanız SSL modunu Full (strict) yapın (WebSocket için proxy destekli).
* Doğrulama: `dig +short api.veilanon.com` VM IP'sini döndürmeli.

80/443'ün dışarıdan erişilebilir olduğundan emin olun (Security List).

## 5. Repo'yu VM'e alma ve yapılandırma

```bash
sudo mkdir -p /opt/veilanon
sudo chown "$USER":"$USER" /opt/veilanon
cd /opt/veilanon
git clone <REPO_URL> repo
cd repo
git checkout <main-or-release-branch>   # Oracle değişiklikleri merge edildikten sonra main
cp infra/oracle/.env.veilanon.example infra/oracle/.env.veilanon
chmod 600 infra/oracle/.env.veilanon
nano infra/oracle/.env.veilanon
```

`.env.veilanon` içinde doldurulması zorunlu alanlar:

* `LIVEKIT_URL`, `LIVEKIT_API_KEY`, `LIVEKIT_API_SECRET` (LiveKit Cloud
  projenizden; **secret yalnızca sunucuda**).
* `BACKUP_RCLONE_REMOTE` (yedek için, örn. `r2crypt:veilanon-backups`).
* İsteğe bağlı: `LIVEKIT_TOKEN_TTL_SECONDS` (default 7200 = 2 saat),
  `BACKUP_RETENTION_DAYS` (default 90).

Diğer Supabase secret'ları (Postgres parolası, JWT_SECRET, ANON_KEY,
SERVICE_ROLE_KEY, DASHBOARD_PASSWORD, JWT_KEYS, JWT_JWKS, ...) **server-side
üretilir**; bu dosyaya yazılmaz.

## 6. Bootstrap

```bash
sudo /opt/veilanon/repo/infra/oracle/scripts/bootstrap.sh
```

Script sırayla şunları yapar:

1. OS paketlerini kurar (`git curl openssl jq ca-certificates python3`,
   `unattended-upgrades`, `fail2ban`, `chrony`, `iptables` +
   `iptables-persistent`; rclone apt'ten gelmezse uyarır).
2. Baseline güvenlik: SSH hardening drop-in (`PasswordAuthentication no`,
   `PermitRootLogin no`; `sshd -t` ile doğrulanır), servislerin etkinleştirilmesi
   ve host iptables'a 80/TCP, 443/TCP, 443/UDP ACCEPT kurallarının eklenip
   `/etc/iptables/rules.v4`'e kalıcı kaydedilmesi.
3. Docker Engine + Compose plugin yoksa resmi Ubuntu/AArch64 repo'sundan kurar;
   global log rotation (`10m` × 3) için `/etc/docker/daemon.json`'u birleştirir.
4. Swap yoksa 4 GB swap oluşturur (12 GB RAM'e ek güvenlik payı).
5. `supabase/supabase` reposunun `self-hosted/v0.8.7` tag'inden yalnızca
   `docker/` ağacını sparse-clone eder → `/opt/veilanon/supabase`.
6. `docker-compose.veilanon.yml` ve Caddyfile'ı Supabase dizinine kopyalar.
7. `supabase/functions/deliver-message` ve `livekit-token` klasörlerini
   `volumes/functions/` altına kopyalar.
8. `.env` yoksa upstream `.env.example`'dan kopyalar;
   `utils/generate-keys.sh --update-env` ve `utils/add-new-auth-keys.sh
   --update-env` ile tüm secret'ları **VM üzerinde** üretir (çıktı ekrana
   basılmaz); sonra `.env.veilanon` override'larını `env_update.py` ile
   işler. `add-new-auth-keys.sh` ayrıca `docker-compose.yml` içindeki
   `GOTRUE_JWT_KEYS` / `API_JWT_JWKS` / `JWT_JWKS` / `SUPABASE_JWKS`
   satırlarını yorumdan çıkarır.
9. `docker compose config --quiet` ve servis listesini doğrular, imajları çeker
   ve `docker compose up -d --wait` ile stack'i başlatır.

> İlk `up` birkaç dakika sürer; `db` init script'leri (auth/storage/realtime
> şemaları) tamamlanmadan migration çalıştırılmamalıdır.

Kontrol:

```bash
cd /opt/veilanon/supabase
sudo docker compose ps          # tüm servisler healthy/running olmalı
sudo ss -tlnp | grep -E ':(80|443|8000|5432|6543)\b'
# Sadece caddy 80/443 açık olmalı; 8000/5432/6543 görünmemeli.
```

## 7. Migration (temiz kurulum)

```bash
sudo /opt/veilanon/repo/infra/oracle/scripts/migrate.sh
```

* `00-selfhost-pre.sql`: `auth.users`, `storage.objects`, `storage.buckets`
  varlığını ve `supabase_realtime` publication'ını doğrular.
* `supabase/migrations/*.sql` (32 dosya) sırayla `psql -v ON_ERROR_STOP=1` ile
  uygulanır.
* `99-selfhost-post.sql`: `public.exec_sql(text)` ve fazladan 3 argümanlı
  `create_dm_channel(uuid,uuid,uuid)` overload'unu (çağıranın üyeliği taklit
  etmesine ve RPC belirsizliğine yol açıyordu) kaldırır; default privilege'ları
  sıkılaştırır; public routine EXECUTE yetkisini `anon`/`public`'ten geri alır;
  app tabloları için `authenticated`/`service_role`, public dizin (`users`,
  `devices`) için `anon` SELECT grant'lerini düzenler; Storage RLS + bucket +
  policy sayısını, Realtime publication tablolarını, `on_auth_user_created`
  trigger'ını ve anon tablo/routine kısıtlarını doğrular.

Güvenlik guard: `public.users` zaten varsa script `FORCE=1` olmadan durur.
`FORCE=1` yalnızca kısmen kalmış temiz kurulumun tekrar uygulanması içindir.

## 8. Sağlık kontrolü ve smoke test

```bash
sudo /opt/veilanon/repo/infra/oracle/scripts/check-health.sh
sudo /opt/veilanon/repo/infra/oracle/scripts/check-health.sh --full
```

`--full`, `smoke_test.py`'yi çalıştırır ve şunları gerçek uç nokta üzerinden
doğrular:

* `/auth/v1/health`, `anon` rolünün `messages` tablosuna erişiminin reddi,
* kayıt (autoconfirm), parola girişi, refresh token, `handle_new_user` trigger'ı
  ile `public.users` satırı ve authenticated self-read,
* PostgREST ile space + channel + membership (RLS aktif),
* `livekit-token` Edge Function: auth'suz 401, üye olmayan 403/404, üye 200 +
  `token`/`url` + JWT claim kontrolü (`sub` = user id, `video.room` =
  `channel-<channel_id>`),
* DM (`create_dm_channel` RPC) ve group DM (`add_channel_members` RPC) üzerinden
  `channel_members` tabanlı üyelik doğrulaması,
* Storage `files` bucket: upload → public download (byte eşleşmesi) → delete,
* temizlik: test space/channel/storage objesi/auth+public users silinir.

## 9. Yedekleme ve restore provası

### rclone crypt kurulumu (sunucuda, interaktif)

```bash
sudo rclone config
# 1) R2/B2 için bir remote oluşturun (örn. `r2`).
# 2) `rclone config` → n → name: r2crypt → storage: crypt → remote: r2:<bucket>/veilanon
#    pass ve salt'ı rclone'un ürettiği güvenli değerlerle doldurun.
#    (pass/salt'ı güvenli bir parola yöneticisinde saklayın; kaybederseniz yedek açılamaz!)
```

`.env.veilanon` içindeki `BACKUP_RCLONE_REMOTE` değeri `r2crypt:veilanon-backups`
gibi olmalıdır (rclone remote adı + path). Değiştirdikten sonra bootstrap'ı
tekrar çalıştırın veya `BACKUP_RCLONE_REMOTE=...` env değişkeniyle scripti
çağırın (`bootstrap.sh` idempotenttir; mevcut `.env`'i korur).

### Yedek alma

```bash
sudo /opt/veilanon/repo/infra/oracle/scripts/backup.sh
```

Üretilenler (rclone crypt ile şifrelenerek uzak hedefe gider):

* `db.dump` — `pg_dump -Fc --no-owner` (tüm auth/storage/realtime/uygulama
  şemaları dahil),
* `storage.tar.gz` — `/opt/veilanon/supabase/volumes/storage`,
* `env.txt` — `.env` snapshot'ı (**secret içerir; crypt zorunlu**),
* `SHA256SUMS`.

Zaman damgalı klasör: `<remote>/YYYYMMDDTHHMMSSZ/`. `BACKUP_RETENTION_DAYS`
gününden eski dosyalar `rclone delete --min-age` ile silinir.

### Otomatik yedek (systemd timer örneği)

```bash
sudo tee /etc/systemd/system/veilanon-backup.service >/dev/null <<'EOF'
[Unit]
Description=veilanon encrypted backup
Wants=network-online.target
After=network-online.target docker.service

[Service]
Type=oneshot
Environment=SUPABASE_DIR=/opt/veilanon/supabase
ExecStart=/opt/veilanon/repo/infra/oracle/scripts/backup.sh
User=root
EOF

sudo tee /etc/systemd/system/veilanon-backup.timer >/dev/null <<'EOF'
[Unit]
Description=Daily veilanon backup

[Timer]
OnCalendar=*-*-* 03:15:00
Persistent=true

[Install]
WantedBy=timers.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable --now veilanon-backup.timer
```

Haftada en az bir kez `systemctl list-timers veilanon-backup.timer` ve
`rclone lsf <remote>:` ile yeni klasörleri kontrol edin.

### Restore provası (canlı DB'ye dokunmaz)

```bash
sudo /opt/veilanon/repo/infra/oracle/scripts/restore-drill.sh
```

Son yedeği indirir, SHA256 doğrular, `veilanon_restore_drill` geçici
veritabanına `pg_restore --no-owner --exit-on-error` ile geri yükler, tablo /
RLS policy / Realtime publication / Storage bucket sayılarını ve
`storage.tar.gz` bütünlüğünü kontrol eder, sonra geçici DB'yi siler.

**Gerçek felaket kurtarma:** restore-drill scriptindeki `pg_restore` adımlarını
`-d postgres` hedefine uygulayın; canlı DB'yi değiştirmeden önce yeni bir VM'de
deneme yapın. `volumes/storage`'ı `tar -xzf storage.tar.gz -C
/opt/veilanon/supabase/volumes` ile geri açın. Gerçek restore bir bakım
penceresi gerektirir; önce `docker compose down`, Postgres volume'unu yedekleyin.

## 10. Loglar, izleme, bakım

```bash
cd /opt/veilanon/supabase
sudo docker compose ps
sudo docker compose logs --tail=100 auth rest realtime storage functions api-gw caddy
sudo docker stats --no-stream
free -h && df -h /
```

* Tüm container'larda `json-file` log rotation vardır (`10m × 3`).
* Disk %80'i geçerse: eski imajları `docker image prune -af` (kullanılmayanlar),
  build cache'i `docker builder prune -af`, eski `/tmp/veilanon-*` artıklarını
  temizleyin. **`docker volume prune` veya `down -v` KULLANMAYIN** — DB ve
  Storage verisini siler.
* Sertifika yenileme Caddy tarafından otomatiktir; `docker compose logs caddy`
  içinde `certificate obtained successfully` görünür.
* `journalctl -u docker --since today` container restart sorunlarını gösterir.

## 11. Güncelleme (yeni Supabase self-hosted sürümü)

1. Önce yedek alın: `sudo .../backup.sh` ve tercihen `restore-drill.sh`.
2. Yeni sürümün release notlarını okuyun (breaking change / yeni env /
   compose değişikliği).
3. `SUPABASE_REF=self-hosted/vX.Y.Z` ile yeni bir dizine sparse clone alıp
   yeni `docker/` dosyalarını mevcut `/opt/veilanon/supabase` içine statik
   dosyalar olarak kopyalayın; `.env`, `volumes/db/data` ve
   `volumes/storage` verilerini koruyun. `docker-compose.veilanon.yml` ve
   Caddyfile'ı repo'dan tekrar kopyalayın; `utils/*.sh` değişikliklerini kontrol
   edin.
4. `cd /opt/veilanon/supabase && sudo docker compose pull && sudo docker compose
   up -d --wait`.
5. `check-health.sh --full` ve `restore-drill.sh` çalıştırın.

## 12. LiveKit secret rotasyonu ve istemci cutover

### Secret rotasyonu

LiveKit API secret artık istemci binary'sinde **yok**; yalnızca Edge Function
container'ının ortamındadır (`functions` servisi). Rotasyon sırası:

1. LiveKit Cloud dashboard'da yeni bir API key oluşturun (eskiyi bir süre
   parallel tutun).
2. Sunucuda `/opt/veilanon/supabase/.env` ve `infra/oracle/.env.veilanon`
   içindeki `LIVEKIT_API_KEY` / `LIVEKIT_API_SECRET` değerlerini yeni key ile
   güncelleyin (`nano`, dosya `chmod 600`).
3. `cd /opt/veilanon/supabase && sudo docker compose up -d functions` (yeni env
   ile yeniden yaratılır). Edge runtime worker'ları yeniden başlar.
4. `check-health.sh --full` ile token akışını doğrulayın.
5. Eski LiveKit API key'i dashboard'dan silin.

**Not:** Eski veilanon release'leri (`v0.0.1` ve öncesi) LiveKit secret'ını
binary içinde taşıyordu; bu yüzden **eski key'i ancak yeni istemci release'i
(v0.0.2+) yayıldıktan sonra silin**. Eski key sızıntısı nedeniyle tüm eski
kullanıcıların güncellenmesi gerekir.

### İstemci release (v0.0.2) CI ayarları

GitHub reposu → **Settings → Secrets and variables → Actions**:

| Secret | Değer |
|---|---|
| `VEILANON_SUPABASE_URL` | `https://api.veilanon.com` |
| `VEILANON_SUPABASE_ANON_KEY` | Sunucudaki `/opt/veilanon/supabase/.env` içindeki `ANON_KEY` (client-safe legacy anon JWT) |
| `VEILANON_LIVEKIT_URL` | LiveKit Cloud `wss://...` URL |
| `VEILANON_LIVEKIT_API_KEY` | LiveKit API key (public identifier) |

* `VEILANON_LIVEKIT_API_SECRET` CI secret'ını **silin** — workflow artık onu
  kullanmıyor/isteme gömmüyor. (Repo'daki `build.yml`'den çıkarıldı.)
* `ANON_KEY` istemcide public kabul edilir; `SERVICE_ROLE_KEY`,
  `SUPABASE_SECRET_KEY`, `POSTGRES_PASSWORD`, `JWT_SECRET`, `JWT_KEYS`,
  `DASHBOARD_PASSWORD` asla istemci/CI build env'ine verilmez.
* `main`'e push otomatik release ürettiğinden, Oracle değişiklikleri merge
  edilmeden ve yukarıdaki secret'lar güncellenmeden yeni sürüm yayınlamayın.
  Eski release binary'leri eski Supabase Cloud projesine bağlı kalır.

### Cutover ve rollback

1. Oracle'da tüm adımlar (`check-health --full`) yeşil olmalı.
2. Yeni istemci release'ini yayınlayın (self-hosted URL + ANON_KEY ile derlenir).
3. Yeni kullanıcılar Oracle'a düşer; eski Supabase Cloud projesi 30 gün
   salt-okunur/arşiv kalır.
4. **Rollback:** Eski release binary'leri çalışmaya devam eder (eski cloud
   projesi erişilebilir olduğu sürece). Yeni release'i geri çekmek gerekirse
   GitHub release'i önceki sürüme döndürün ve CI secret'larını eski proje
   değerlerine çevirip yeni bir release cut edin. **Oracle'da oluşan yeni veri
   eski cloud projesine taşınmaz**; veri kaybını önlemek için cutover öncesi
   kullanıcı iletişimi ve gerekirse kısa geri dönüş penceresi planlayın.

## 13. Sorun giderme

| Belirti | Olası neden / çözüm |
|---|---|
| Caddy sertifika hatası | `api.veilanon.com` A kaydı yanlış / proxy açık / 80-443 Security List'te kapalı. `dig` + Security List kontrol edin; `docker compose logs caddy`. |
| Auth 500 / JWT doğrulama hatası | `add-new-auth-keys.sh` çalışmamış veya `docker-compose.yml` içindeki `JWT_KEYS`/`JWT_JWKS` satırları yorumlu. `grep -n 'JWT_KEYS\|JWT_JWKS' /opt/veilanon/supabase/docker-compose.yml`; gerekirse `cd /opt/veilanon/supabase && sudo sh utils/add-new-auth-keys.sh --update-env` sonra `up -d`. |
| `migrate.sh`: auth.users / storage.objects bulunamadı | Stack yeni açıldı, servisler bootstrap tamamlamadı. `docker compose ps` ile `auth`/`storage` sağlığını bekleyin, 30 sn sonra tekrar çalıştırın. |
| `migrate.sh`: 99 post SQL hata | Hata mesajındaki doğrulama satırına bakın (storage policy sayısı, RLS, publication, grant). Migration'ların hepsinin uygulandığından emin olun. |
| Edge `livekit-token` 500 `server_misconfigured` | `functions` container'ında `LIVEKIT_URL/API_KEY/SECRET` yok; `.env` içinde dolu mu ve `COMPOSE_FILE` üç katman mı kontrol edin; `docker compose up -d functions`. |
| Edge `livekit-token` 401 | İstemci Authorization Bearer user JWT göndermiyor veya token süresi dolmuş. |
| Edge `livekit-token` 403/404 | Kanal üyeliği yok / kanal RLS ile görünmüyor (DM'de `channel_members` kaydı eksik). |
| Storage upload 403 | Bucket policy veya `storage.objects` grant'leri eksik; `99-selfhost-post.sql` doğrulamasını kontrol edin. |
| Rust build CI'da LiveKit hatası | CI'dan `VEILANON_LIVEKIT_API_SECRET` kaldırıldı; `build.yml` güncel branch'te mi ve secret listesi temiz mi kontrol edin. |
| Container OOM / restart | `docker stats`, `free -h`, `dmesg -T | grep -i oom`; swap aktif mi? Gerekirse `docker-compose.veilanon.yml` bellek limitlerini gözden geçirin. |
| Disk doldu | `df -h /`, `docker system df`; log rotation zaten açık. Eski imaj/cache temizleyin, **volume prune yapmayın**. |

## 14. Dosya haritası

```
infra/oracle/
├── README.md                        Bu runbook
├── .env.veilanon.example            Sunucu override şablonu (secret'ları bootstrap üretir)
├── docker-compose.veilanon.yml      Port reset + mem_limit + log rotation + LiveKit env
├── Caddyfile                        upstream v0.8.7 Caddyfile'ının pinlenmiş kopyası
├── sql/
│   ├── 00-selfhost-pre.sql          auth/storage varlık + supabase_realtime publication
│   └── 99-selfhost-post.sql         exec_sql/3-arg RPC drop, grant/RLS/publication/trigger doğrulama
└── scripts/
    ├── bootstrap.sh                 VM paketleri, Docker, swap, upstream clone, secrets, up
    ├── migrate.sh                   sıralı migration + post hardening
    ├── env_update.py                .env KEY=VALUE birleştirici (Python stdlib)
    ├── check-health.sh              container + auth health + disk/RAM/portlar (+ --full)
    ├── smoke_test.py                uçtan uca stdlib smoke test
    ├── backup.sh                    pg_dump + storage + env → rclone crypt
    ├── restore-drill.sh             son yedeği geçici DB'ye restore edip doğrular
    └── memory-keepalive.py          Opsiyonel Oracle idle-reclamation bellek ballast'ı
```

**Doğrulama durumu:** Compose katmanları (`docker compose config`),
`env_update.py` ve tüm Python scriptleri `py_compile`, bash scriptleri
`bash -n` ile doğrulanmıştır. Migration zinciri (`00-selfhost-pre.sql` + 32
migration + `99-selfhost-post.sql`) PostgreSQL 17 üzerinde stub auth/storage
şemalarıyla temiz kurulumda çalıştırılıp doğrulanmıştır; gerçek Oracle VM
üzerinde canlı stack/smoke test kurulum sırasında `check-health.sh --full`
ile yapılır.
