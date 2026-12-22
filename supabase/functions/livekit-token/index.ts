// veilanon :: livekit-token — Deno Edge Function (control plane)
//
// Issues a short-lived LiveKit access token for a member of a channel (space
// channel or DM/group channel) so the desktop client can join voice/video
// rooms. Room names are derived server-side from the channel id, so a caller
// cannot request a token for an arbitrary room.
//
// SECURITY RULES:
//   * JWT is verified through Supabase Auth on every call.
//   * Membership of the requested channel is verified before any token is
//     issued:
//       - space channels: memberships(space_id, user_id)
//       - DM/group channels (space_id IS NULL): channel_members(channel_id, user_id)
//   * Tokens are NEVER logged, stored, or returned anywhere except the
//     response body.
//   * The LiveKit API secret only exists in server-side environment variables
//     (never in the desktop binary).
//
// LiveKit grants used here:
//   roomJoin=true, canPublish/canSubscribe/canPublishData per request (or true).
// The LiveKit server verifies the token signature (HS256, shared secret).

import { createClient } from "https://esm.sh/@supabase/supabase-js@2.49.1";
// Deno-native npm import, pinned. jsonwebtoken runs on Deno's built-in
// Node.js compatibility layer (needs no extra flags on Deno Deploy).
import jwt from "npm:jsonwebtoken@9.0.2";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL");
const SUPABASE_ANON_KEY = Deno.env.get("SUPABASE_ANON_KEY");
const LIVEKIT_API_KEY = Deno.env.get("LIVEKIT_API_KEY");
const LIVEKIT_API_SECRET = Deno.env.get("LIVEKIT_API_SECRET");
const LIVEKIT_URL = Deno.env.get("LIVEKIT_URL");

const DEFAULT_TOKEN_TTL_SECONDS = 2 * 60 * 60; // 2 hours
const MAX_TOKEN_TTL_SECONDS = 6 * 60 * 60;
const TOKEN_NBF_LEEWAY_SECONDS = 30;
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

const ALLOWED_ORIGINS = [
  "https://veilanon.com",
  "http://localhost:1420",
  "tauri://localhost",
];

function getAllowedOrigin(req: Request): string {
  const origin = req.headers.get("origin") ?? "";
  return ALLOWED_ORIGINS.includes(origin) ? origin : ALLOWED_ORIGINS[0];
}

function corsHeaders(req: Request) {
  return {
    "Access-Control-Allow-Origin": getAllowedOrigin(req),
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  };
}

function json(body: unknown, status = 200, req?: Request): Response {
  const cors = req ? corsHeaders(req) : {
    "Access-Control-Allow-Origin": ALLOWED_ORIGINS[0],
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  };
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json", ...cors },
  });
}

interface LiveKitTokenBody {
  channel_id: string;
  canPublish?: boolean;
  canSubscribe?: boolean;
  canPublishData?: boolean;
}

function validateBody(raw: unknown): { ok: true; body: LiveKitTokenBody } | { ok: false; error: string } {
  if (raw === null || typeof raw !== "object" || Array.isArray(raw)) {
    return { ok: false, error: "invalid_body" };
  }
  const b = raw as Record<string, unknown>;

  if (typeof b.channel_id !== "string" || !UUID_RE.test(b.channel_id)) {
    return { ok: false, error: "invalid_channel_id" };
  }
  for (const key of ["canPublish", "canSubscribe", "canPublishData"] as const) {
    if (b[key] !== undefined && typeof b[key] !== "boolean") {
      return { ok: false, error: `invalid_${key}` };
    }
  }

  return {
    ok: true,
    body: {
      channel_id: b.channel_id,
      canPublish: typeof b.canPublish === "boolean" ? b.canPublish : true,
      canSubscribe: typeof b.canSubscribe === "boolean" ? b.canSubscribe : true,
      canPublishData: typeof b.canPublishData === "boolean" ? b.canPublishData : true,
    },
  };
}

function tokenTtlSeconds(): number {
  const parsed = Number(Deno.env.get("LIVEKIT_TOKEN_TTL_SECONDS") ?? DEFAULT_TOKEN_TTL_SECONDS);
  if (!Number.isFinite(parsed) || parsed <= 0) {
    return DEFAULT_TOKEN_TTL_SECONDS;
  }
  return Math.min(Math.floor(parsed), MAX_TOKEN_TTL_SECONDS);
}

Deno.serve(async (req: Request): Promise<Response> => {
  if (req.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: corsHeaders(req) });
  }
  if (req.method !== "POST") {
    return json({ error: "method_not_allowed" }, 405, req);
  }

  if (!SUPABASE_URL || !SUPABASE_ANON_KEY) {
    console.error("[livekit-token] missing SUPABASE env");
    return json({ error: "server_misconfigured" }, 500, req);
  }
  if (!LIVEKIT_API_KEY || !LIVEKIT_API_SECRET || !LIVEKIT_URL) {
    console.error("[livekit-token] missing LIVEKIT env");
    return json({ error: "server_misconfigured" }, 500, req);
  }

  const authHeader = req.headers.get("Authorization");
  if (!authHeader) {
    return json({ error: "unauthorized" }, 401, req);
  }

  const supabase = createClient(SUPABASE_URL, SUPABASE_ANON_KEY, {
    global: { headers: { Authorization: authHeader } },
  });

  const { data: { user }, error: userError } = await supabase.auth.getUser();
  if (userError || !user) {
    return json({ error: "unauthorized" }, 401, req);
  }

  let parsed: unknown;
  try {
    parsed = await req.json();
  } catch {
    return json({ error: "invalid_json" }, 400, req);
  }

  const validated = validateBody(parsed);
  if (!validated.ok) {
    return json({ error: validated.error }, 400, req);
  }
  const body = validated.body;

  // Channel lookup through the caller-scoped client. RLS only exposes
  // channels the caller may see; explicit membership verification below is
  // still required because authenticated channel reads are broad in this app.
  const { data: channelRow, error: channelError } = await supabase
    .from("channels")
    .select("id, space_id")
    .eq("id", body.channel_id)
    .maybeSingle();

  if (channelError) {
    console.error(`[livekit-token] channel lookup failed uid=${user.id} ch=${body.channel_id}`);
    return json({ error: "channel_lookup_failed" }, 500, req);
  }
  if (!channelRow) {
    return json({ error: "channel_not_found_or_not_member" }, 404, req);
  }

  if (channelRow.space_id == null) {
    // DM / group channel membership.
    const { data: cmRow, error: cmError } = await supabase
      .from("channel_members")
      .select("channel_id")
      .eq("channel_id", body.channel_id)
      .eq("user_id", user.id)
      .maybeSingle();
    if (cmError || !cmRow) {
      return json({ error: "not_a_member" }, 403, req);
    }
  } else {
    // Space channel membership.
    const { data: membershipRow, error: membershipError } = await supabase
      .from("memberships")
      .select("space_id")
      .eq("space_id", channelRow.space_id)
      .eq("user_id", user.id)
      .maybeSingle();
    if (membershipError || !membershipRow) {
      return json({ error: "not_a_member" }, 403, req);
    }
  }

  // Profile metadata for the participant tile (avatar, display name).
  const { data: profileRow } = await supabase
    .from("users")
    .select("username, display_name, avatar_hash")
    .eq("id", user.id)
    .maybeSingle();

  const avatarHash =
    profileRow && typeof profileRow.avatar_hash === "string" && profileRow.avatar_hash.length > 0
      ? profileRow.avatar_hash
      : null;
  const displayName =
    (profileRow && typeof profileRow.display_name === "string" && profileRow.display_name.trim()) ||
    (profileRow && typeof profileRow.username === "string" && profileRow.username.trim()) ||
    (typeof user.email === "string" && user.email.length > 0 ? user.email.split("@")[0] : user.id);

  // LiveKit participant identity must be unique and stable per user. The raw
  // user UUID matches the profile modal / moderation views in the client.
  const identity = user.id;
  const room = `channel-${body.channel_id}`;

  const now = Math.floor(Date.now() / 1000);
  const ttl = tokenTtlSeconds();
  const metadata = JSON.stringify({
    avatarHash,
    avatar_hash: avatarHash,
    accentColor: "var(--veil-brand)",
    themeColor: "var(--veil-brand)",
  });

  const at: Record<string, unknown> = {
    iss: LIVEKIT_API_KEY,
    sub: identity,
    name: displayName,
    nbf: now - TOKEN_NBF_LEEWAY_SECONDS,
    exp: now + ttl,
    metadata,
    video: {
      room,
      roomJoin: true,
      canPublish: body.canPublish,
      canSubscribe: body.canSubscribe,
      canPublishData: body.canPublishData,
    },
  };

  const token = jwt.sign(at, LIVEKIT_API_SECRET, {
    algorithm: "HS256",
    header: { typ: "JWT" },
  });

  // Metadata-only log line. NEVER log the token or the secret.
  console.log(
    `[livekit-token] ok uid=${user.id} ch=${body.channel_id} room=${room} ttl=${ttl}s`,
  );

  return json({ token, url: LIVEKIT_URL }, 200, req);
});
