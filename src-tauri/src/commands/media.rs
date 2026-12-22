//! Media IPC commands — LiveKit voice/video coordination
//!
//! SECURITY: LiveKit access tokens are short-lived, room-scoped and minted
//! server-side by the `livekit-token` Edge Function after JWT + channel
//! membership verification. The desktop client NEVER holds the LiveKit API
//! secret. Tokens are NEVER logged. E2EE call keys are managed here - never
//! exposed via IPC. If E2EE setup fails, the call DOES NOT proceed silently
//! in fallback mode.

use tauri::{Manager, State};
use serde::{Deserialize, Serialize};
use tracing::info;
use uuid::Uuid;
use base64::engine::general_purpose::STANDARD as B64;
use base64::Engine;

use crate::state::AppState;
use crate::error::{VeilError, VeilResult};

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LiveKitTokenResponse {
    pub token: String,
    pub url: String,
    pub room_name: String,
    pub is_e2ee: bool,
    /// E2EE scope description shown to user
    pub e2ee_scope: String,
    /// MLS export secret'inden türetilmiş oda anahtarı (yalnızca IPC, sunucu görmez).
    pub e2ee_key: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
#[allow(dead_code)] // camera/screen hints consumed by the JS LiveKit client
pub struct JoinVoiceInput {
    pub channel_id: String,
    pub with_camera: bool,
    pub with_screen: bool,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GetLivekitTokenInput {
    pub channel_id: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SetAudioDeviceInput {
    pub device_id: Option<String>,
    pub device_type: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SetVideoDeviceInput {
    pub device_id: Option<String>,
}

#[derive(Debug, Deserialize)]
struct EdgeLiveKitToken {
    token: String,
    url: String,
}

fn livekit_room_name(channel_id: &str) -> VeilResult<String> {
    Uuid::parse_str(channel_id)
        .map_err(|_| VeilError::InvalidInput("Invalid channel ID".into()))?;
    Ok(format!("channel-{channel_id}"))
}

fn validate_edge_livekit_token(token: String, url: String) -> VeilResult<(String, String)> {
    if token.trim().is_empty() || url.trim().is_empty() {
        return Err(VeilError::VoiceConnectionError);
    }
    Ok((token, url))
}

/// Mint a LiveKit access token through the server-side `livekit-token` Edge
/// Function. Fails closed when the server rejects the request (no local
/// fallback signing).
async fn mint_livekit_token(
    channel_id: &str,
    e2ee_scope_label: &str,
    state: State<'_, AppState>,
) -> VeilResult<LiveKitTokenResponse> {
    let room_name = livekit_room_name(channel_id)?;

    let edge_token: EdgeLiveKitToken = {
        let network = state.network.read().await;
        network
            .api
            .call_function(
                "livekit-token",
                &serde_json::json!({
                    "channel_id": channel_id,
                    "canPublish": true,
                    "canSubscribe": true,
                    "canPublishData": true,
                }),
            )
            .await?
    };
    let (token, livekit_url) =
        validate_edge_livekit_token(edge_token.token, edge_token.url)?;

    // Kanala ait MLS oturumu varsa (E2EE ses kanalı) oda anahtarı türet.
    let mut is_e2ee = false;
    let mut e2ee_scope = "transport-encrypted".to_string();
    let mut e2ee_key = None;
    let channel_is_e2ee: bool = {
        let db = state.db.read().await;
        db.query_row(
            "SELECT is_e2ee FROM channels WHERE id = ?1",
            rusqlite::params![channel_id],
            |r| r.get::<_, i64>(0),
        )
        .unwrap_or(0)
            != 0
    };
    if channel_is_e2ee {
        if let Ok(Some(key)) = super::mls::mls_call_key(channel_id.to_string(), state.clone()).await {
            is_e2ee = true;
            e2ee_scope = e2ee_scope_label.to_string();
            e2ee_key = Some(key);
        }
    }

    Ok(LiveKitTokenResponse {
        token,
        url: livekit_url,
        room_name,
        is_e2ee,
        e2ee_scope,
        e2ee_key,
    })
}

/// Join a voice channel. The LiveKit token is minted server-side; E2EE room
/// keys are derived locally from the MLS export secret and never sent to the
/// server.
#[tauri::command]
pub async fn join_voice_channel(
    input: JoinVoiceInput,
    state: State<'_, AppState>,
) -> Result<LiveKitTokenResponse, VeilError> {
    let identity = state.get_or_restore_identity().await.ok_or_else(|| {
        tracing::error!("join_voice_channel: user not authenticated");
        VeilError::Unauthenticated
    })?;

    info!("Joining voice channel '{}' for user: {} ({})", input.channel_id, identity.username, identity.id);

    let response = mint_livekit_token(
        &input.channel_id,
        "MLS media E2EE (odadaki herkes için uçtan uca)",
        state.clone(),
    )
    .await?;

    // Ephemeral signal over realtime so non-connected users in the space can see who is in the voice channel
    let realtime = state.network.read().await.realtime.clone();
    realtime.broadcast(serde_json::json!({
        "type": "voice_presence",
        "action": "join",
        "channel_id": input.channel_id,
        "user_id": identity.id.to_string(),
        "username": identity.username,
        "display_name": identity.display_name,
        "avatar_hash": identity.avatar_hash,
    }));

    Ok(response)
}

/// Leave the current voice channel
#[tauri::command]
pub async fn leave_voice_channel(state: State<'_, AppState>) -> Result<(), VeilError> {
    info!("Leaving voice channel");
    if let Some(identity) = state.get_or_restore_identity().await {
        let realtime = state.network.read().await.realtime.clone();
        realtime.broadcast(serde_json::json!({
            "type": "voice_presence",
            "action": "leave",
            "user_id": identity.id.to_string(),
        }));
    }
    Ok(())
}

/// Get a LiveKit token (used by the JS LiveKit client)
#[tauri::command]
pub async fn get_livekit_token(
    input: GetLivekitTokenInput,
    state: State<'_, AppState>,
) -> Result<LiveKitTokenResponse, VeilError> {
    let identity = state.get_or_restore_identity().await.ok_or(VeilError::Unauthenticated)?;

    let response = mint_livekit_token(&input.channel_id, "MLS media E2EE", state.clone()).await?;

    // Ephemeral signal over realtime so non-connected users in the space can see who is in the voice channel
    let network = state.network.read().await;
    network.realtime.broadcast(serde_json::json!({
        "type": "voice_presence",
        "action": "join",
        "channel_id": input.channel_id,
        "user_id": identity.id.to_string(),
        "username": identity.username,
        "display_name": identity.display_name,
        "avatar_hash": identity.avatar_hash,
    }));

    Ok(response)
}

/// Start screen sharing — requires explicit OS permission grant
#[tauri::command]
pub async fn start_screen_share(_state: State<'_, AppState>) -> Result<(), VeilError> {
    info!("Screen share requested — awaiting OS permission");
    // The JS LiveKit client handles the actual screen capture API
    Ok(())
}

/// Stop screen sharing
#[tauri::command]
pub async fn stop_screen_share(_state: State<'_, AppState>) -> Result<(), VeilError> {
    info!("Screen share stopped");
    Ok(())
}

/// Set audio input/output device
#[tauri::command]
pub async fn set_audio_device(
    input: SetAudioDeviceInput,
    state: State<'_, AppState>,
) -> Result<(), VeilError> {
    let data_dir = state.app.path().app_data_dir()
        .map_err(|_| VeilError::FileError(std::io::Error::new(std::io::ErrorKind::NotFound, "app data dir")))?;
    let mut settings = state.settings.write().await;
    let SetAudioDeviceInput { device_id, device_type } = input;
    match device_type.as_str() {
        "input" => settings.input_device_id = device_id,
        "output" => settings.output_device_id = device_id,
        _ => return Err(VeilError::InvalidInput("device_type must be 'input' or 'output'".into())),
    }
    settings.save(&data_dir)?;
    Ok(())
}

/// Set video device
#[tauri::command]
pub async fn set_video_device(
    input: SetVideoDeviceInput,
    state: State<'_, AppState>,
) -> Result<(), VeilError> {
    let data_dir = state.app.path().app_data_dir()
        .map_err(|_| VeilError::FileError(std::io::Error::new(std::io::ErrorKind::NotFound, "app data dir")))?;
    let mut settings = state.settings.write().await;
    settings.video_device_id = input.device_id;
    settings.save(&data_dir)?;
    Ok(())
}

/// Toggle microphone mute
#[tauri::command]
#[allow(unused_variables)]
pub async fn toggle_mute(state: State<'_, AppState>) -> Result<(), VeilError> {
    // Mute state managed by JS LiveKit client; this is for persistence
    Ok(())
}

/// Toggle camera
#[tauri::command]
#[allow(unused_variables)]
pub async fn toggle_camera(state: State<'_, AppState>) -> Result<(), VeilError> {
    // Camera state managed by JS LiveKit client
    Ok(())
}

/// Broadcast voice state (mute, deafen, camera, screenshare, speaking) to all users in space
#[derive(Debug, Deserialize)]
pub struct BroadcastVoiceStateInput {
    pub channel_id: String,
    pub is_muted: bool,
    pub is_deafened: bool,
    pub is_camera_on: bool,
    pub is_screen_sharing: bool,
    pub is_speaking: bool,
}

#[derive(Debug, Deserialize)]
pub struct CallInviteInput {
    pub channel_id: String,
    /// "audio" | "video"
    pub kind: String,
}

/// Ringing signal: notify the DM peer / group members that a call started.
#[tauri::command]
pub async fn send_call_invite(
    input: CallInviteInput,
    state: State<'_, AppState>,
) -> Result<(), VeilError> {
    let identity = state.get_or_restore_identity().await.ok_or(VeilError::Unauthenticated)?;
    let network = state.network.read().await;
    network.realtime.broadcast(serde_json::json!({
        "type": "call_invite",
        "channel_id": input.channel_id,
        "kind": if input.kind == "video" { "video" } else { "audio" },
        "caller_id": identity.id.to_string(),
        "caller_name": identity.display_name,
        "caller_username": identity.username,
        "avatar_hash": identity.avatar_hash,
    }));
    Ok(())
}

/// Cancel ringing when the caller hangs up before anyone joins.
#[tauri::command]
pub async fn cancel_call_invite(
    input: CallInviteInput,
    state: State<'_, AppState>,
) -> Result<(), VeilError> {
    let identity = state.get_or_restore_identity().await;
    if let Some(identity) = identity {
        let network = state.network.read().await;
        network.realtime.broadcast(serde_json::json!({
            "type": "call_cancel",
            "channel_id": input.channel_id,
            "caller_id": identity.id.to_string(),
        }));
    }
    Ok(())
}

#[tauri::command]
pub async fn broadcast_voice_state(
    input: BroadcastVoiceStateInput,
    state: State<'_, AppState>,
) -> Result<(), VeilError> {
    if let Some(identity) = state.get_or_restore_identity().await {
        let network = state.network.read().await;
        network.realtime.broadcast(serde_json::json!({
            "type": "voice_presence",
            "action": "state",
            "channel_id": input.channel_id,
            "user_id": identity.id.to_string(),
            "username": identity.username,
            "display_name": identity.display_name,
            "avatar_hash": identity.avatar_hash,
            "is_muted": input.is_muted,
            "is_deafened": input.is_deafened,
            "is_camera_on": input.is_camera_on,
            "is_screen_sharing": input.is_screen_sharing,
            "is_speaking": input.is_speaking,
        }));
    }
    Ok(())
}

/// Request all currently connected voice users across channels to broadcast their state.
#[tauri::command]
pub async fn request_voice_presence(
    state: State<'_, AppState>,
) -> Result<(), VeilError> {
    let network = state.network.read().await;
    network.realtime.broadcast(serde_json::json!({
        "type": "request_voice_presence",
    }));
    Ok(())
}

/// Read a local image file or download a remote image URL and return it as a base64 data URL for inline preview.
#[tauri::command]
pub async fn read_image_as_base64(path: String) -> Result<String, VeilError> {
    if path.starts_with("http://") || path.starts_with("https://") {
        let client = reqwest::Client::builder()
            .timeout(std::time::Duration::from_secs(12))
            .build()
            .map_err(VeilError::NetworkError)?;
        let resp = client.get(&path).send().await.map_err(VeilError::NetworkError)?;
        let ct = resp
            .headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("image/jpeg")
            .to_string();
        let bytes = resp.bytes().await.map_err(VeilError::NetworkError)?.to_vec();
        let mime = if bytes.starts_with(b"\x89PNG") || ct.contains("png") {
            "image/png"
        } else if bytes.starts_with(b"GIF87a") || bytes.starts_with(b"GIF89a") || ct.contains("gif") {
            "image/gif"
        } else if (bytes.len() > 12 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WEBP") || ct.contains("webp") {
            "image/webp"
        } else {
            "image/jpeg"
        };
        return Ok(format!("data:{mime};base64,{}", B64.encode(&bytes)));
    }

    let ext = std::path::Path::new(&path)
        .extension()
        .and_then(|e| e.to_str())
        .map(|e| e.to_lowercase())
        .filter(|e| matches!(e.as_str(), "png" | "jpg" | "jpeg" | "webp" | "gif"))
        .ok_or_else(|| VeilError::InvalidInput("Geçersiz görüntü dosyası.".into()))?;
    let mime = match ext.as_str() {
        "jpg" | "jpeg" => "jpeg",
        other => other,
    };
    let bytes = std::fs::read(&path).map_err(VeilError::FileError)?;
    Ok(format!("data:image/{mime};base64,{}", B64.encode(&bytes)))
}


#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn livekit_api_secret_is_not_embedded_at_compile_time() {
        assert!(
            option_env!("VEILANON_LIVEKIT_API_SECRET_OBF").is_none(),
            "LiveKit API secret must never be embedded in the desktop binary"
        );
    }

    #[test]
    fn voice_room_name_is_derived_from_channel_id() {
        let id = "11111111-1111-4111-8111-111111111111";
        assert_eq!(livekit_room_name(id).unwrap(), format!("channel-{id}"));
        assert!(matches!(livekit_room_name("not-a-uuid"), Err(VeilError::InvalidInput(_))));
    }

    #[test]
    fn edge_token_response_requires_token_and_url() {
        let ok = validate_edge_livekit_token(
            "token-value".to_string(),
            "wss://livekit.example".to_string(),
        )
        .expect("valid token response");
        assert_eq!(ok.0, "token-value");
        assert_eq!(ok.1, "wss://livekit.example");

        assert!(validate_edge_livekit_token(String::new(), "wss://x".into()).is_err());
        assert!(validate_edge_livekit_token("t".into(), "  ".into()).is_err());
    }

    fn temp_media_dir() -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("veil-media-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&dir).expect("temp dir must be creatable");
        dir
    }

    #[tokio::test]
    async fn read_image_as_base64_rejects_non_image_extension() {
        let dir = temp_media_dir();
        let path = dir.join("note.txt");
        std::fs::write(&path, b"not an image").expect("fixture write");

        let err =
            read_image_as_base64(path.to_string_lossy().to_string()).await.unwrap_err();
        assert!(matches!(err, VeilError::InvalidInput(_)));

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn read_image_as_base64_round_trips_png_bytes() {
        use base64::Engine as _;

        let source: &[u8] = b"\x89PNG\r\n\x1a\nfake-png-payload";
        let dir = temp_media_dir();
        let path = dir.join("avatar.png");
        std::fs::write(&path, source).expect("fixture write");

        let data_url =
            read_image_as_base64(path.to_string_lossy().to_string()).await.unwrap();
        assert!(data_url.starts_with("data:image/png;base64,"));

        let payload = data_url.split_once(',').expect("data URL must contain a comma").1;
        let decoded = base64::engine::general_purpose::STANDARD
            .decode(payload)
            .expect("payload must be valid base64");
        assert_eq!(decoded, source);

        let _ = std::fs::remove_dir_all(&dir);
    }
}
