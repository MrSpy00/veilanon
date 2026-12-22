# veilanon — Mimari

Bu belge veilanon'un katmanlı mimarisini, güven sınırlarını ve bileşen değiştirilebilirliğini tanımlar. Hedef okuyucu: katkıda bulunacak geliştiriciler ve kendi sunucusunu çalıştıracak topluluk yöneticileri.

## 1. Katmanlı diyagram

```
┌─────────────────────────────────────────────────────────────────────┐
│  UI Katmanı (SvelteKit / Svelte 5)                                  │
│  Kanallar, roller, profil, ayarlar, köprü sihirbazı (yerel)         │
└───────────────────────────────┬─────────────────────────────────────┘
                                │ Tauri IPC (invoke/emit) — yalnızca
                                │ serileştirilmiş komutlar; DOM'dan
                                │ anahtara erişim YOK
┌───────────────────────────────▼─────────────────────────────────────┐
│  Çekirdek (Rust)                                                     │
│  ┌──────────────┐ ┌──────────────┐ ┌──────────────┐ ┌──────────────┐ │
│  │ Kripto       │ │ Yerel Mağaza │ │ Çevrimdışı   │ │ Adaptör      │ │
│  │ (AEAD, X25519│ │ (SQLite +    │ │ Kuyruk       │ │ Katmanı      │ │
│  │ Ed25519,     │ │ AES-256-GCM) │ │ (çıktı sırası│ │ (trait'ler)  │ │
│  │ Argon2id)    │ │              │ │ korunur)     │ │              │ │
│  └──────────────┘ └──────────────┘ └──────────────┘ └──────────────┘ │
└───────┬───────────────────┬───────────────────┬──────────────────────┘
        │ şifreli zarf      │ şifreli blob      │ sinyalleme
┌───────▼─────────┐ ┌───────▼─────────┐ ┌───────▼──────────────────────┐
│ VERİ DÜZLEMİ    │ │ MEDYA DÜZLEMİ   │ │ KONTROL DÜZLEMİ               │
│ Oracle Always   │ │ Supabase Storage│ │ Self-hosted Supabase (Oracle) │
│ Free üzerinde   │ │ (şifreli blob)  │ │ Auth + PostgREST + Realtime + │
│ self-hosted      │ │ + LiveKit Cloud │ │ Edge Fn'ler (deliver-message, │
│ PostgreSQL 17    │ │ SFU             │ │ livekit-token) + LiveKit SFU  │
│ (şifreli zarf)   │ │                 │ │                               │
└─────────────────┘ └─────────────────┘ └───────────────────────────────┘
```

Kontrol düzlemi Oracle Cloud Always Free üzerindeki tek A1 VM'de
(`api.veilanon.com`) self-hosted Supabase `self-hosted/v0.8.7` olarak çalışır;
kurulum ve operasyon `infra/oracle/README.md`'dedir. Statik site
`veilanon.com` Vercel'de kalır.

## 2. Düzlemler ve güven sınırları

### Kontrol düzlemi (Control plane)
- **Ne yapar:** Auth (GoTrue), üyelik doğrulama, davetler, varlık (presence) kovası, LiveKit token düzenleme, `deliver-message` ile şifreli zarf alımı. Oracle Always Free üzerinde tek A1 VM'de self-hosted Supabase yığını (`api.veilanon.com`): Postgres 17, GoTrue, PostgREST, Realtime, Storage, Edge Functions, Caddy (TLS) ve iç API gateway.
- **Güven varsayımı:** Düzlem **güvenilmezdir**. Yalnızca şifreli zarfları ve metadata'yı görür. Düzlemi işleten operatör (aegisSoft veya self-host eden topluluk) içerik düzeyinde **hiçbir şey** okuyamaz.
- **Sınır:** İstemci → düzlem geçişi daima AES-256-GCM zarfıdır; düzlem → istemci geçişi daima imzalı (Ed25519) metadata'dır.

### Veri düzlemi (Data plane)
- Mesaj gövdeleri (ciphertext) self-hosted Postgres 17'de tutulur. Dosya, avatar ve banner blob'ları Supabase Storage bucket'larında (`files`, `avatars`, `banners`) istemci tarafında AES-256-GCM ile şifrelenmiş olarak durur; dosya anahtarları rastgele UUID'dir — dosya adı asla saklanmaz. `files.r2_key` sütun adı geriye dönük uyumluluk için korunmuştur; değer aslında Supabase Storage object path'idir.
- Cloudflare R2, Upstash Redis ve Qdrant bu build'de **kullanılmaz** (`.env.example`'da rezerve anahtarlar olarak durur). R2/B2 yalnızca Oracle dışı şifreli yedek hedefi olarak önerilir (`rclone crypt`).

### Medya düzlemi (Media plane)
- Ses/görüntü/ekran paylaşımı LiveKit Cloud SFU üzerinden akar. Token'lar `livekit-token` Edge Function tarafından **sunucu tarafında** HS256 imzalanır (varsayılan TTL 2 saat, üst sınır 6 saat); LiveKit API secret masaüstü istemcisine gömülmez. Token alabilmek için kanal üyeliği şarttır: space kanallarında `memberships`, DM/group DM kanallarında (`space_id IS NULL`) `channel_members`. Oda adı sunucuda `channel-{channel_id}` olarak türetilir; `sub` = kullanıcı UUID'si, `name` = görünen ad, `metadata` = avatar/accent bilgisi. E2EE oda anahtarı MLS export secret'inden istemcide türetilir ve sunucuya gitmez. LiveKit E2EE anahtar yönetimi için bkz. `CRYPTO_DECISIONS.md`.

## 3. Güven sınırları (trust boundaries) — özet tablo

| Sınır | Geçen veri | Şifreleme | Kim doğrular? |
| --- | --- | --- | --- |
| UI (WebView) → Rust çekirdek | komutlar, olaylar | süreç içi IPC | Tauri `invoke` allowlist'i (capabilities) |
| Rust → yerel SQLite | düz metin mesajlar | AES-256-GCM (uygulama katmanı) | anahtar yalnız Rust'ta |
| Rust → Supabase (self-hosted) | zarf (ciphertext+iv) | AES-256-GCM | — (sunucu çözemez) |
| Rust → Supabase Storage | şifreli blob | AES-256-GCM | — (sunucu çözemez) |
| Rust → LiveKit Cloud | medya akışı | DTLS-SRTP + MLS E2EE (E2EE kanallarda) | LiveKit tokeni (Edge Function'da imzalanır) |
| Edge Fn → Postgres | JWT claim'leri | — | RLS politikaları + kanal üyeliği kontrolü |

## 4. IPC yüzeyi

Tauri 2 capabilities dosyası (dokunulmaz kural gereği sınırlı) yalnızca şu komutları açığa çıkarır:

- `crypto_*`: anahtar türetme (Argon2id), şifrele/çöz, imzala/doğrula — ham anahtar **asla** JS'e dönmez.
- `store_*`: yerel mağazaya okuma/yazma (şifreleme Rust tarafında saydam).
- `queue_*`: çevrimdışı kuyruk yönetimi.
- `sync_*`: zarf indirme/teslim (adaptör üzerinden).
- `bridge_*`: Discord köprüsü (yalnızca OAuth2 oturumu).

WebView içinde çalışan JS'in kriptografik anahtar erişimi yoktur; XSS riski "anahtar çalınamaz" seviyesine indirilir (içerik yine de okunabilir, bkz. THREAT_MODEL).

## 5. Bileşen değiştirilebilirliği

Tüm dış servisler Rust tarafında trait arkasındadır. Varsayılan kurulum ücretsiz katmanlarla çalışır:

| Bileşen | Varsayılan | Değiştirme yolu | Ücretsiz katman / not |
| --- | --- | --- | --- |
| Control plane | Oracle Always Free üzerinde self-hosted Supabase v0.8.7 (`api.veilanon.com`) | `ControlPlane` trait | Supabase self-hosted (2 OCPU / 12 GB A1 VM); yerel yalnız mod (degrade) |
| Postgres | Self-hosted Supabase Postgres 17 (aynı VM) | aynı trait üzerinden harici Postgres | Always Free blok depolama (150 GB boot) |
| Auth | Self-hosted GoTrue (Supabase Auth) | OIDC adaptörü (Keycloak vb.) | Aynı VM; e-posta autoconfirm (port 25 kapalı) |
| Blob | Supabase Storage (`files`, `avatars`, `banners`) | `BlobStore` trait (S3 uyumlu) | Aynı VM diski; Oracle dışı yedek R2/B2 + rclone crypt |
| Realtime/varlık | Self-hosted Supabase Realtime | Upstash Redis pub/sub (kullanılmıyor) | Aynı VM; Upstash rezerve |
| Medya | LiveKit Cloud (Build ücretsiz plan) | self-host LiveKit OSS | 5.000 dk/ay, 50 GB/ay, 100 eşzamanlı; token sunucu Edge Function'da |
| Hata izleme | Sentry | kapalı / kendi istatistik | Sentry free (opt-in) |
| Vektör (ops.) | — (kullanılmıyor) | self-host Qdrant | Qdrant rezerve |

Adaptör değiştirmek `src-tauri/src/adapters/` içindeki trait implementasyonunu değiştirmektir; üst katmanlar etkilenmez. Bu belgeye göre **infra yalnızca adaptörlerdir**, çekirdek koddan bağımsız yaşar.

## 6. Yerel düzen (on-disk)

```
~/.local/share/veilanon/   (Windows: %APPDATA%\veilanon)
├── store.db            ← SQLite (şifreli sütunlar AES-256-GCM)
├── keys/               ← yerel kimlik (X25519 + Ed25519, OS keychain'de)
└── queue/              ← çevrimdışı kuyruk (şifreli zarflar)
```

Yerel anahtar OS keychain'de saklanır; SQLite anahtarı keychain'den türetilir. Disk şifreleme alternatifi olarak SQLCipher drop-in seçeneği `CRYPTO_DECISIONS.md` AD-6'da belgelenmiştir.

## 7. Başlatma sırası (boot sequence)

1. Rust çekirdek başlar; keychain'de kimlik arar → yoksa üretir (X25519 + Ed25519).
2. Yerel mağaza açılır; anahtar Argon2id ile türetilir (AD-2), sütunlar çözülmeye hazır hale gelir.
3. Adaptör katmanı `.env`'den yapılandırmayı okur; Supabase yoksa **yerel-only** moda düşer (ağ kapalı uyarısı).
4. Kontrol düzlemi erişilebilirse: auth restore, cihaz kaydı (varsa), mekân/kanal/rol çekimi.
5. Çevrimdışı kuyruk boşaltılır — sıra korunarak (`queue_*`).

## 8. Mesaj akışı (mutlu yol)

```
A cihazı                              Sunucu                         B cihazı
─────────                            ───────                        ─────────
1. AES-256-GCM ile şifrele
2. deliver-message Edge Fn ────────► 3. RLS: üyelik kontrolü
                                     4. messages tablosuna zarf
5. Realtime olayı (yalnız id) ◄────  6. olay fanout (id + kanal)
7. zarfı çek, yerelde çöz, doğrula
```

Sunucu 2–6 arasında yalnızca zarfı taşır; çözme yalnızca 1 ve 7'dedir.

## 9. Hata ve kesinti felsefesi

- Sunucu hataları istemcide **asla** düz metni açığa çıkarmaz; hata mesajları yalnızca id/kanal referansı taşır.
- Kesinti: kuyrukta birikir; önce-sonra sırası istemci saatine göre korunur (`client_created_at`).
- Yerel mağaza her zaman yazılabilir; ağ yalnızca "senkron fırsatı"dır (yerel-first ilkesi).

## 10. Telemetri sınırları

- Hata raporları (Sentry) opt-in'dir; içerik alanları gönderim öncesi strip edilir.
- Anonim istatistik yoktur; PRIVACY_SCOPE matrisindeki metadata dışında sunucuya bir şey gitmez.

## 11. Adaptör sürümleme

Adaptör trait'leri semver taşır; kırıcı değişiklik yeni trait sürümü + geçiş sürümü demektir. `.env` anahtarları `VEILANON_` önekiyle sürümlenir; bilinmeyen anahtar uyarı üretir, çökmez.
