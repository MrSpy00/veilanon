# veilanon — Supabase kurulum rehberi (Oracle Always Free self-hosted)

Bu rehber, veilanon kontrol düzlemini **Oracle Cloud Always Free** üzerinde
çalışan self-hosted Supabase yığınına (`api.veilanon.com`) bağlamak için
gereken adımları özetler. Ayrıntılı VM/DNS/güvenlik/yedekleme runbook'u:

👉 **[`infra/oracle/README.md`](../infra/oracle/README.md)**

> Gizlilik ilkesi: Sunucu **asla** düz metin mesaj içeriği, dosya adı veya
> arama metni saklamaz. `messages` tablosu yalnızca istemci tarafında
> AES-256-GCM ile şifrelenmiş zarf (ciphertext + iv) tutar. Bu, şema
> tasarımıyla zorlanır — politikayla değil.

---

## 1. Mimari özeti

* **Backend:** Oracle Cloud Always Free üzerinde tek `VM.Standard.A1.Flex`
  (2 OCPU / 12 GB RAM, Ubuntu 24.04 aarch64, 150 GB boot volume). Üzerinde
  Supabase resmi self-hosted Docker stack'i **`self-hosted/v0.8.7`** çalışır
  (Postgres 17, GoTrue, PostgREST, Realtime, Storage + imgproxy, postgres-meta,
  Studio, edge-runtime, Envoy API gateway, Supavisor, Caddy).
* **Public uç nokta:** `https://api.veilanon.com` (Caddy + Let's Encrypt).
  Statik site `veilanon.com` Vercel'de kalır. API yolları bulutla aynıdır:
  `/auth/v1`, `/rest/v1`, `/graphql/v1`, `/realtime/v1`, `/storage/v1`,
  `/functions/v1`.
* **Yalnızca açık portlar:** 80/TCP, 443/TCP, 443/UDP (Caddy). `5432`, `6543`
  (Supavisor) ve `8000` (api-gw) host'a publish edilmez.
* **Veri:** `public` şema migration'ları `supabase/migrations/` (32 dosya) ile
  uygulanır; Storage bucket'ları `files` (50 MB), `avatars` (10 MB),
  `banners` (15 MB). Mevcut Supabase Cloud verisi taşınmaz (temiz kurulum).
* **LiveKit:** Cloud Build ücretsiz planı korunur. Erişim token'ları
  `livekit-token` Edge Function tarafından **sunucu tarafında** imzalanır;
  API secret masaüstü istemci binary'sine gömülmez.
* **Yedek:** Oracle dışına (R2/B2 + `rclone crypt`) şifreli günlük yedek:
  `pg_dump -Fc`, Storage volume, `.env` snapshot'ı ve SHA256 checksum'ları.

## 2. Kurulum adımları (özet)

Tüm komutlar VM üzerinde ve repo kökünden çalıştırılır:

```bash
# 1) Sunucu override dosyası (secret'lar bootstrap'te üretilir)
cp infra/oracle/.env.veilanon.example infra/oracle/.env.veilanon
chmod 600 infra/oracle/.env.veilanon
# LIVEKIT_URL / LIVEKIT_API_KEY / LIVEKIT_API_SECRET / BACKUP_RCLONE_REMOTE doldurun

# 2) Paketler, Docker, swap, Supabase v0.8.7 dosyaları, Edge Functions,
#    server-side secret üretimi, compose override'ları, ilk `up -d --wait`
sudo infra/oracle/scripts/bootstrap.sh

# 3) Şema + RLS + realtime + storage migration'ları (temiz kurulum; FORCE'suz guard)
sudo infra/oracle/scripts/migrate.sh

# 4) Sağlık + uçtan uca smoke test
sudo infra/oracle/scripts/check-health.sh --full

# 5) Yedek ve restore provası
sudo infra/oracle/scripts/backup.sh
sudo infra/oracle/scripts/restore-drill.sh
```

`bootstrap.sh` şunları **sunucuda** üretir ve `$SUPABASE_DIR/.env` içine
(`/opt/veilanon/supabase/.env`, `chmod 600`) yazar; ekrana basmaz, repoya
girmez:

| Anahtar | Kaynak |
|---|---|
| `POSTGRES_PASSWORD`, `DASHBOARD_PASSWORD` | `utils/generate-keys.sh` |
| `JWT_SECRET`, `ANON_KEY`, `SERVICE_ROLE_KEY` | `utils/generate-keys.sh` |
| `SECRET_KEY_BASE`, `REALTIME_DB_ENC_KEY`, `VAULT_ENC_KEY`, `PG_META_CRYPTO_KEY`, Logflare/S3/MinIO anahtarları | `utils/generate-keys.sh` |
| `JWT_KEYS`, `JWT_JWKS`, `SUPABASE_PUBLISHABLE_KEY`, `SUPABASE_SECRET_KEY`, `ANON_KEY_ASYMMETRIC`, `SERVICE_ROLE_KEY_ASYMMETRIC` | `utils/add-new-auth-keys.sh` (compose'daki JWT_KEYS/JWKS satırlarını da açar) |
| `LIVEKIT_*`, `BACKUP_RCLONE_REMOTE`, URL/auth/limit override'ları | `infra/oracle/.env.veilanon` → `env_update.py` |

### Auth ayarları (GoTrue)

`.env.veilanon` içindeki değerler:

* `ENABLE_ANONYMOUS_USERS=true`, `ENABLE_EMAIL_SIGNUP=true`,
  `ENABLE_EMAIL_AUTOCONFIRM=true`, `DISABLE_SIGNUP=false`,
  `JWT_EXPIRY=3600`, `SITE_URL=https://veilanon.com`,
  `API_EXTERNAL_URL=https://api.veilanon.com/auth/v1`.
* İstemci iç e-posta adresleri (`<kullanıcı>@user.veilanon.internal`) gerçek
  posta kutusu değildir; autoconfirm sayesinde doğrulama e-postası gerekmez.
  Oracle Always Free outbound TCP 25'i kapattığı için SMTP placeholder
  değerlerdir (`SMTP_HOST=localhost`, `SMTP_PORT=2500`).

### Edge Functions

`bootstrap.sh`, repodaki fonksiyonları `$SUPABASE_DIR/volumes/functions/`
altına kopyalar (`deliver-message`, `livekit-token`). Edge runtime ortamı
upstream compose'dan gelir:

* `SUPABASE_URL=http://api-gw:8000` (iç ağ), `SUPABASE_ANON_KEY=${ANON_KEY}`,
  `SUPABASE_SERVICE_ROLE_KEY=${SERVICE_ROLE_KEY}`, `VERIFY_JWT=false`
  (fonksiyonlar kendi JWT doğrulamasını yapar).
* `functions` servisine yalnızca compose override üzerinden eklenen sunucu
  değişkenleri: `LIVEKIT_URL`, `LIVEKIT_API_KEY`, `LIVEKIT_API_SECRET`,
  `LIVEKIT_TOKEN_TTL_SECONDS` (varsayılan 7200 = 2 saat, üst sınır 6 saat).

`livekit-token` fonksiyonu:

1. `Authorization: Bearer <user jwt>` ile Supabase Auth üzerinden kullanıcıyı
   doğrular (auth'suz → `401`).
2. `channel_id` (UUID) alır; odayı sunucu tarafında `channel-{channel_id}`
   olarak türetir.
3. Kanal üyeliğini doğrular:
   * `channels.space_id` doluysa `memberships(space_id, user_id)` (space kanalı),
   * `channels.space_id` NULL ise `channel_members(channel_id, user_id)`
     (DM ve group DM kanalları).
   Üye değilse `403` (kanal görünmüyorsa `404`) döner.
4. `users` profilinden `display_name`/`username` ve `avatar_hash` alır;
   LiveKit token'ı `sub = user.id` (ham UUID), `name = görünen ad`,
   `metadata = {avatarHash, avatar_hash, accentColor, themeColor}` ve
   `video: {room, roomJoin, canPublish, canSubscribe, canPublishData}` ile
   HS256 imzalar.
5. Yalnızca `{token, url}` döner; token/secret loglanmaz.

`deliver-message` değişmeden self-hosted gateway üzerinden çalışır.

## 3. İstemci (desktop) bağlantısı

İstemci build/çalışma zamanı `.env` anahtarları (release CI secret'ları):

| Anahtar | Değer |
|---|---|
| `VEILANON_SUPABASE_URL` | `https://api.veilanon.com` |
| `VEILANON_SUPABASE_ANON_KEY` | Sunucudaki `.env` içindeki `ANON_KEY` (public client key) |
| `VEILANON_LIVEKIT_URL` | LiveKit Cloud `wss://...` |
| `VEILANON_LIVEKIT_API_KEY` | LiveKit API key (public identifier) |

* `VEILANON_LIVEKIT_API_SECRET` artık **istemciye gömülmez**; ne repo
  `.env`'inde ne de CI release env'inde kullanılır. LiveKit rotasyonu ve
  istemci cutover adımları `infra/oracle/README.md` bölüm 12'dedir.
* Yeni release (`v0.0.2+`) yalnızca `api.veilanon.com`'a bağlanır. Eski
  release binary'leri eski Supabase Cloud projesine bağlı kalır (30 gün
  salt-okunur/arşiv).
* Servis role / secret key (`SERVICE_ROLE_KEY`, `SUPABASE_SECRET_KEY`,
  `POSTGRES_PASSWORD`, `JWT_SECRET`, `JWT_KEYS`, `DASHBOARD_PASSWORD`) asla
  istemciye veya CI build ortamına verilmez.

Yerel geçici doğrulama (anon key ile):

```bash
# Auth health
curl -fsS https://api.veilanon.com/auth/v1/health

# Anon REST private tabloya erişemez (401/403 beklenir)
curl -s -o /dev/null -w "%{http_code}\n" \
  -H "apikey: $ANON_KEY" -H "Authorization: Bearer $ANON_KEY" \
  "https://api.veilanon.com/rest/v1/messages?select=id&limit=1"
```

Tam uçtan uca doğrulama için `infra/oracle/scripts/check-health.sh --full`
(`smoke_test.py`: auth signup/login/refresh, RLS, PostgREST, `livekit-token`
401/403/200 + DM membership, Storage upload/download/delete, cleanup).

## 4. Migration ve güvenlik kontrolleri

`migrate.sh` sırayla:

1. `infra/oracle/sql/00-selfhost-pre.sql` — `auth.users`, `storage.objects`,
   `storage.buckets` ve `supabase_realtime` publication ön kontrolleri.
2. `supabase/migrations/*.sql` (32 dosya, `ON_ERROR_STOP=1`).
3. `infra/oracle/sql/99-selfhost-post.sql`:
   * `public.exec_sql(text)` SECURITY DEFINER RPC'sini ve fazladan 3 argümanlı
     `create_dm_channel` overload'unu **kaldırır** (ikinci overload üyelik
     taklitine ve 2 argümanlı RPC çağrısında belirsizliğe yol açıyordu),
   * `ALTER DEFAULT PRIVILEGES` ile gelecekteki public nesneler için
     anon/authenticated/service_role varsayılan yetkilerini geri alır,
   * app tabloları için `authenticated` + `service_role`, public dizin
     aramaları için `anon` SELECT yalnızca `users` + `devices` (signup
     öncesi kullanıcı adı / cihaz anahtarı sorgusu) olacak şekilde grant
     düzenler; public routine EXECUTE yetkisini `anon`/`public`'ten geri alır,
   * `storage.objects` RLS + `anon/authenticated` tablo yetkileri,
     `files`/`avatars`/`banners` bucket'ları ve 12 storage policy'sini,
   * `on_auth_user_created` trigger'ını, realtime publication tablolarını
     ve anon least-privilege kurallarını doğrular.

`public.users` zaten varsa `migrate.sh` `FORCE=1` olmadan durur (yanlışlıkla
ikinci kez uygulamayı/veri karışmasını engeller).

## 5. Güvenlik notları

1. **Least privilege:** `anon` rolü yalnızca Auth, Storage policy'leri ve
   `users`/`devices` SELECT yapabilir; `messages`, `spaces`, `channels`,
   `memberships`, `channel_members`, `invites`, `roles`, `role_members`,
   `presence`, `files`, `friendships`, `bans`, `audit_events` tablolarında
   SELECT yetkisi yoktur (RLS ayrıca katmanlıdır).
2. **RLS her sorguyu filtreler:** `is_space_member()` / `is_channel_member()`
   SECURITY DEFINER + sabit `search_path`; kullanıcı yalnızca üyesi olduğu alan
   ve DM kanallarını görebilir. `authenticated` geniş SELECT grant'ine sahip
   olsa da RLS zorunludur — `99-selfhost-post.sql` bunu doğrular.
3. **Forum / DM / group DM:** `channels.space_id` NULL olabilir; üyelik
   `channel_members` üzerinden çözülür (mesaj RLS ve `livekit-token` aynı
   kuralı kullanır).
4. **`messages` şemasında düz metin sütunu yoktur.** Content, filename ve
   search index sunucuda yoktur; şema düzeyinde imkânsızdır.
5. **Denetim günlüğü yalnızca service_role'a açıktır.** `audit_events` içerik
   taşımaz, yalnızca olay tipi + hedef kimliği.
6. **Davet kabulü yalnızca `accept_invite()` ile yapılır** — atomik doğrulama
   + kullanım sayacı + üyelik ataması tek fonksiyonda.
7. **Studio erişimi** Caddy HTTP Basic Auth arkasındadır
   (`DASHBOARD_USERNAME` + sunucuda üretilen güçlü `DASHBOARD_PASSWORD`);
   `/auth/v1`, `/rest/v1`, `/storage/v1`, `/functions/v1` gibi API yolları
   Caddy'de Basic Auth'a takılmadan `api-gw:8000`'e gider.
8. **Secret hijyeni:** `.env` ve `.env.veilanon` sunucuda `chmod 600`;
   yedeklerdeki `env.txt` yalnızca `rclone crypt` ile şifrelenerek Oracle
   dışına çıkar. Secret'lar asla commit/issue/sohbet'e yazılmaz.

## 6. Yerel geliştirme vs Oracle self-hosted

| Mod | Backend | LiveKit token |
|---|---|---|
| Yerel-only (degrade) | yok; tüm veri cihazda E2EE | — (ses yok) |
| Oracle self-hosted (`api.veilanon.com`) | Oracle Always Free üzerinde Supabase v0.8.7 (Postgres 17 + Storage + Auth + Realtime + Edge Functions) | Sunucudaki `livekit-token` Edge Function (secret client'ta yok) |

İki mod arasında geçiş için istemci `.env` değerleri yeterlidir; uygulama
kodunda değişiklik gerekmez. R2/Upstash/Qdrant yapılandırma anahtarları geriye
dönük uyumluluk için `.env.example`'da durur ancak mevcut build'de
**kullanılmaz** (bloblar Supabase Storage'da; R2 yalnızca yedek hedefi olarak
önerilir).
