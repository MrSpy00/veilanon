#!/usr/bin/env python3
"""veilanon self-hosted smoke test (Python stdlib only).

Exercises the public Oracle endpoint end-to-end:
  * Auth health, signup (autoconfirm), password sign-in, refresh token
  * anon REST denial on private tables, authenticated self profile read
  * Space + channel + membership creation via PostgREST (RLS active)
  * Edge Function livekit-token:
      - unauthenticated -> 401
      - non-member -> 403/404
      - space-channel member -> 200 + signed token/url
      - DM + group-DM channel_members -> 200 (DM-aware membership path)
      - token payload room/sub/iss sanity
  * Storage files bucket upload -> public download -> delete
  * Cleanup of test rows / auth users / storage object

Usage:
  python3 infra/oracle/scripts/smoke_test.py \
      --supabase-dir /opt/veilanon/supabase

If --base-url/--anon-key are omitted they are read from
<supabase-dir>/.env (SUPABASE_PUBLIC_URL and ANON_KEY).
"""

from __future__ import annotations

import argparse
import base64
import json
import ssl
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
import uuid
from pathlib import Path


class SmokeFailure(RuntimeError):
    pass


def log(message: str) -> None:
    print(f"[smoke] {message}", flush=True)


def passed(message: str) -> None:
    print(f"[smoke] PASS {message}", flush=True)


def parse_env_file(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    if not path.is_file():
        return values
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        values[key.strip()] = value.strip()
    return values


class HttpClient:
    def __init__(self, base_url: str, apikey: str, jwt: str | None = None, insecure: bool = False):
        self.base_url = base_url.rstrip("/")
        self.apikey = apikey
        self.jwt = jwt
        self.insecure = insecure

    def request(
        self,
        method: str,
        path: str,
        *,
        json_body: object | None = None,
        raw_body: bytes | None = None,
        headers: dict[str, str] | None = None,
        send_auth: bool = True,
        content_type: str | None = None,
    ) -> tuple[int, bytes, dict[str, str]]:
        url = self.base_url + path
        h: dict[str, str] = {"apikey": self.apikey}
        if send_auth and self.jwt:
            h["Authorization"] = f"Bearer {self.jwt}"
        data: bytes | None = None
        if raw_body is not None:
            data = raw_body
            if content_type:
                h["Content-Type"] = content_type
        elif json_body is not None:
            data = json.dumps(json_body).encode("utf-8")
            h["Content-Type"] = "application/json"
        if headers:
            h.update(headers)

        req = urllib.request.Request(url, data=data, headers=h, method=method)
        context = ssl._create_unverified_context() if self.insecure else None
        try:
            with urllib.request.urlopen(req, timeout=30, context=context) as resp:
                return resp.status, resp.read(), dict(resp.headers)
        except urllib.error.HTTPError as exc:
            return exc.code, exc.read(), dict(exc.headers)
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            reason = getattr(exc, "reason", exc)
            raise SmokeFailure(f"network error on {method} {path}: {reason}") from exc

    def json_request(self, method: str, path: str, **kwargs) -> tuple[int, object | None, bytes, dict[str, str]]:
        status, body, headers = self.request(method, path, **kwargs)
        try:
            parsed = json.loads(body.decode("utf-8")) if body else None
        except (UnicodeDecodeError, json.JSONDecodeError):
            parsed = None
        return status, parsed, body, headers


def require(condition: bool, message: str) -> None:
    if not condition:
        raise SmokeFailure(message)


def expect_status(step: str, status: int, allowed: tuple[int, ...]) -> None:
    require(status in allowed, f"{step}: beklenmeyen HTTP status {status} (beklenen {allowed})")
    passed(step)


def first_row(parsed: object) -> dict:
    if isinstance(parsed, dict):
        return parsed
    if isinstance(parsed, list) and parsed and isinstance(parsed[0], dict):
        return parsed[0]
    raise SmokeFailure("PostgREST beklenen satiri dondurmedi")


def decode_jwt_payload(token: str) -> dict:
    parts = token.split(".")
    require(len(parts) == 3, "Edge token uc parcali JWT degil")
    payload = parts[1]
    padding = "=" * (-len(payload) % 4)
    try:
        decoded = base64.urlsafe_b64decode(payload + padding)
        obj = json.loads(decoded.decode("utf-8"))
    except Exception as exc:  # noqa: BLE001
        raise SmokeFailure(f"Edge token payload cozulemedi: {exc}") from exc
    require(isinstance(obj, dict), "Edge token payload JSON nesnesi degil")
    return obj


def sql_uuid(value: str) -> str:
    return "'" + str(uuid.UUID(value)) + "'"


def run_psql(supabase_dir: Path, sql: str) -> None:
    subprocess.run(
        [
            "docker",
            "compose",
            "exec",
            "-T",
            "db",
            "psql",
            "-v",
            "ON_ERROR_STOP=1",
            "-U",
            "postgres",
            "-d",
            "postgres",
            "-q",
            "-c",
            sql,
        ],
        cwd=str(supabase_dir),
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        text=True,
    )


def create_user(base: str, apikey: str, label: str, insecure: bool) -> dict:
    anon = HttpClient(base, apikey, jwt=apikey, insecure=insecure)
    suffix = uuid.uuid4().hex[:12]
    email = f"smoke-{label}-{suffix}@user.veilanon.internal"
    password = f"Smoke-{uuid.uuid4().hex}!aA1"
    username = f"smoke_{label}_{suffix}"

    status, parsed, _body, _headers = anon.json_request(
        "POST",
        "/auth/v1/signup",
        json_body={
            "email": email,
            "password": password,
            "data": {"username": username, "display_name": f"Smoke {label}"},
        },
    )
    require(status in (200, 201), f"signup {label}: HTTP {status}")
    user_obj = parsed.get("user") if isinstance(parsed, dict) else None
    require(isinstance(user_obj, dict) and isinstance(user_obj.get("id"), str), f"signup {label}: user id yok")

    access_token = parsed.get("access_token") if isinstance(parsed, dict) else None
    refresh_token = parsed.get("refresh_token") if isinstance(parsed, dict) else None
    if not access_token:
        # Autoconfirm disabled or session not returned: fall back to password sign-in.
        status, parsed, _body, _headers = anon.json_request(
            "POST",
            "/auth/v1/token?grant_type=password",
            json_body={"email": email, "password": password},
        )
        require(status == 200 and isinstance(parsed, dict), f"signin {label}: HTTP {status}")
        access_token = parsed.get("access_token")
        refresh_token = parsed.get("refresh_token")
        user_obj = parsed.get("user") if isinstance(parsed.get("user"), dict) else user_obj

    require(isinstance(access_token, str) and access_token != "", f"signup/signin {label}: access_token yok")
    require(isinstance(refresh_token, str) and refresh_token != "", f"signup/signin {label}: refresh_token yok")
    passed(f"auth signup/session user {label}")

    return {
        "id": user_obj["id"],
        "email": email,
        "password": password,
        "access": access_token,
        "refresh": refresh_token,
    }


def rest_create(client: HttpClient, table: str, payload: dict, step: str) -> dict:
    status, parsed, _body, _headers = client.json_request(
        "POST",
        f"/rest/v1/{table}",
        json_body=payload,
        headers={"Prefer": "return=representation"},
    )
    require(status in (200, 201), f"{step}: HTTP {status}")
    row = first_row(parsed)
    passed(step)
    return row


def rpc_void(client: HttpClient, fn: str, payload: dict, step: str) -> None:
    status, _parsed, _body, _headers = client.json_request(
        "POST",
        f"/rest/v1/rpc/{fn}",
        json_body=payload,
        headers={"Prefer": "return=minimal"},
    )
    expect_status(step, status, (200, 204))


def call_edge_token(client: HttpClient, body: dict, *, send_auth: bool = True) -> tuple[int, object | None, bytes, dict[str, str]]:
    return client.json_request(
        "POST",
        "/functions/v1/livekit-token",
        json_body=body,
        send_auth=send_auth,
    )


def main() -> int:
    parser = argparse.ArgumentParser(description="veilanon self-hosted smoke test")
    parser.add_argument("--base-url", default=None, help="Public Supabase URL (default: SUPABASE_PUBLIC_URL from .env)")
    parser.add_argument("--anon-key", default=None, help="Anon key (default: ANON_KEY from .env)")
    parser.add_argument(
        "--supabase-dir",
        default="/opt/veilanon/supabase",
        help="Supabase stack directory (reads .env; used for psql cleanup)",
    )
    parser.add_argument("--env-file", default=None, help="Explicit .env path (default: <supabase-dir>/.env)")
    parser.add_argument("--skip-db-cleanup", action="store_true", help="Do not delete test rows/users via psql")
    parser.add_argument("--insecure", action="store_true", help="Skip TLS certificate verification (local testing only)")
    args = parser.parse_args()

    supabase_dir = Path(args.supabase_dir)
    env_path = Path(args.env_file) if args.env_file else supabase_dir / ".env"
    env_values = parse_env_file(env_path)

    base = args.base_url or env_values.get("SUPABASE_PUBLIC_URL", "")
    apikey = args.anon_key or env_values.get("ANON_KEY", "")
    if not base:
        print(f"[smoke] ERROR: --base-url verilmedi ve {env_path} icinde SUPABASE_PUBLIC_URL yok", file=sys.stderr)
        return 2
    if not apikey:
        print(f"[smoke] ERROR: --anon-key verilmedi ve {env_path} icinde ANON_KEY yok", file=sys.stderr)
        return 2
    base = base.rstrip("/")

    log(f"hedef: {base}")
    state: dict[str, object] = {
        "users": [],
        "space_id": None,
        "channel_ids": [],
        "storage_key": None,
        "storage_deleted": False,
        "token_a": None,
    }
    exit_code = 0

    anon = HttpClient(base, apikey, jwt=apikey, insecure=args.insecure)

    def cleanup() -> None:
        nonlocal exit_code
        # Best-effort storage object removal if the flow aborted before DELETE.
        if state["storage_key"] and not state["storage_deleted"] and state["token_a"]:
            user_a = HttpClient(base, apikey, jwt=str(state["token_a"]), insecure=args.insecure)
            try:
                user_a.request(
                    "DELETE",
                    "/storage/v1/object/files/" + urllib.parse.quote(str(state["storage_key"]), safe="/"),
                )
            except SmokeFailure:
                pass
        if args.skip_db_cleanup:
            log("DB cleanup atlandi (--skip-db-cleanup)")
            return
        if not (supabase_dir / "docker-compose.yml").is_file():
            log(f"UYARI: {supabase_dir}/docker-compose.yml yok; DB cleanup atlandi")
            return
        try:
            statements = []
            if state["space_id"]:
                statements.append(f"DELETE FROM public.spaces WHERE id = {sql_uuid(str(state['space_id']))};")
            channel_ids = [str(c) for c in state["channel_ids"]]  # type: ignore[union-attr]
            if channel_ids:
                joined = ", ".join(sql_uuid(c) for c in channel_ids)
                statements.append(f"DELETE FROM public.channels WHERE id IN ({joined});")
            if state["storage_key"]:
                key = str(state["storage_key"]).replace("'", "''")
                statements.append(
                    "DELETE FROM storage.objects WHERE bucket_id = 'files' AND name = 'smoke-test/" + key + "';"
                )
            user_ids = [str(u) for u in state["users"]]  # type: ignore[union-attr]
            if user_ids:
                joined = ", ".join(sql_uuid(u) for u in user_ids)
                statements.append(f"DELETE FROM public.users WHERE id IN ({joined});")
                statements.append(f"DELETE FROM auth.users WHERE id IN ({joined});")
            if statements:
                run_psql(supabase_dir, " ".join(statements))
                log("Test verileri temizlendi (spaces/channels/storage/auth.users/public.users)")
        except (subprocess.CalledProcessError, OSError) as exc:
            log(f"UYARI: DB cleanup basarisiz: {exc}")

    try:
        # ── 1. Auth health ────────────────────────────────────────────────────
        status, _body, _headers = anon.request("GET", "/auth/v1/health")
        expect_status("auth health", status, (200,))

        # ── 2. anon cannot read private tables ────────────────────────────────
        status, _body, _headers = anon.request("GET", "/rest/v1/messages?select=id&limit=1")
        expect_status("anon REST messages denied", status, (401, 403))

        # ── 3. User A: signup, refresh, profile read ──────────────────────────
        user_a = create_user(base, apikey, "a", args.insecure)
        state["users"].append(user_a["id"])  # type: ignore[union-attr]
        state["token_a"] = user_a["access"]

        status, parsed, _body, _headers = anon.json_request(
            "POST",
            "/auth/v1/token?grant_type=refresh_token",
            json_body={"refresh_token": user_a["refresh"]},
        )
        require(status == 200 and isinstance(parsed, dict), f"refresh token: HTTP {status}")
        new_access = parsed.get("access_token")
        require(isinstance(new_access, str) and new_access != "", "refresh token: yeni access_token yok")
        user_a["access"] = new_access
        state["token_a"] = new_access
        passed("auth refresh_token")

        client_a = HttpClient(base, apikey, jwt=user_a["access"], insecure=args.insecure)

        status, parsed, _body, _headers = client_a.json_request(
            "GET",
            f"/rest/v1/users?id=eq.{user_a['id']}&select=id,username",
        )
        require(status == 200 and isinstance(parsed, list) and len(parsed) == 1, f"self profile read: HTTP {status}")
        require(parsed[0].get("id") == user_a["id"], "self profile id eslesmesi basarisiz")
        passed("auth trigger + authenticated users self read")

        # ── 4. Space + channel + membership via PostgREST (RLS enforced) ─────
        space = rest_create(
            client_a,
            "spaces",
            {"name": f"smoke-space-{uuid.uuid4().hex[:8]}", "owner_id": user_a["id"]},
            "create space",
        )
        state["space_id"] = space["id"]

        channel = rest_create(
            client_a,
            "channels",
            {"space_id": space["id"], "name": "smoke-voice", "channel_type": "voice"},
            "create space channel",
        )
        state["channel_ids"].append(channel["id"])  # type: ignore[union-attr]

        rest_create(
            client_a,
            "memberships",
            {"space_id": space["id"], "user_id": user_a["id"]},
            "create membership",
        )

        # ── 5. Edge livekit-token: unauthenticated -> 401 ─────────────────────
        edge_anon = HttpClient(base, apikey, jwt=None, insecure=args.insecure)
        status, _parsed, _body, _headers = call_edge_token(
            edge_anon, {"channel_id": channel["id"]}, send_auth=False
        )
        expect_status("edge livekit-token without auth denied", status, (401,))

        # ── 6. Edge livekit-token: A is a space member -> 200 + token/url ─────
        status, parsed, _body, _headers = call_edge_token(
            client_a,
            {
                "channel_id": channel["id"],
                "canPublish": True,
                "canSubscribe": True,
                "canPublishData": True,
            },
        )
        require(status == 200 and isinstance(parsed, dict), f"edge livekit-token as member: HTTP {status}")
        token = parsed.get("token")
        url = parsed.get("url")
        require(isinstance(token, str) and token != "", "edge token bos")
        require(isinstance(url, str) and url.startswith(("wss://", "ws://")), "edge livekit url gecersiz")
        claims = decode_jwt_payload(token)
        require(claims.get("sub") == user_a["id"], "edge token sub != user id")
        require(claims.get("iss") not in (None, ""), "edge token iss yok")
        require(claims.get("name") not in (None, ""), "edge token name yok")
        video = claims.get("video")
        require(isinstance(video, dict), "edge token video grants yok")
        require(video.get("room") == f"channel-{channel['id']}", "edge token room adi beklenmedik")
        require(video.get("roomJoin") is True, "edge token roomJoin true degil")
        passed("edge livekit-token space member token/url + payload sanity")

        # ── 7. User B: non-member -> 403/404 ──────────────────────────────────
        user_b = create_user(base, apikey, "b", args.insecure)
        state["users"].append(user_b["id"])  # type: ignore[union-attr]
        client_b = HttpClient(base, apikey, jwt=user_b["access"], insecure=args.insecure)

        status, _parsed, _body, _headers = call_edge_token(client_b, {"channel_id": channel["id"]})
        expect_status("edge livekit-token non-member denied", status, (403, 404))

        # ── 8. DM channel via create_dm_channel RPC -> both members allowed ────
        dm = rest_create(
            client_a,
            "channels",
            {"space_id": None, "name": "smoke-dm", "channel_type": "dm"},
            "create DM channel",
        )
        state["channel_ids"].append(dm["id"])  # type: ignore[union-attr]
        rpc_void(
            client_a,
            "create_dm_channel",
            {"p_channel_id": dm["id"], "p_peer_user_id": user_b["id"]},
            "rpc create_dm_channel",
        )

        for label, client in (("A", client_a), ("B", client_b)):
            status, parsed, _body, _headers = call_edge_token(client, {"channel_id": dm["id"]})
            require(status == 200 and isinstance(parsed, dict), f"edge DM token {label}: HTTP {status}")
            require(isinstance(parsed.get("token"), str) and parsed.get("token"), f"edge DM token {label} bos")
            require(isinstance(parsed.get("url"), str) and parsed.get("url"), f"edge DM url {label} bos")
            passed(f"edge livekit-token DM member {label}")

        # ── 9. Group DM via add_channel_members RPC -> B allowed ───────────────
        group = rest_create(
            client_a,
            "channels",
            {"space_id": None, "name": "smoke-group", "channel_type": "group_dm"},
            "create group DM channel",
        )
        state["channel_ids"].append(group["id"])  # type: ignore[union-attr]
        rpc_void(
            client_a,
            "add_channel_members",
            {"p_channel_id": group["id"], "p_user_ids": [user_a["id"], user_b["id"]]},
            "rpc add_channel_members",
        )
        status, parsed, _body, _headers = call_edge_token(client_b, {"channel_id": group["id"]})
        require(status == 200 and isinstance(parsed, dict) and parsed.get("token"), f"edge group DM token B: HTTP {status}")
        passed("edge livekit-token group DM member B")

        # ── 10. Storage files bucket: upload -> public download -> delete ─────
        storage_key = f"smoke-test/{uuid.uuid4().hex}.bin"
        state["storage_key"] = storage_key
        payload_bytes = b"veilanon-smoke-" + uuid.uuid4().bytes
        quoted_key = urllib.parse.quote(storage_key, safe="/")
        status, _body, _headers = client_a.request(
            "POST",
            "/storage/v1/object/files/" + quoted_key,
            raw_body=payload_bytes,
            content_type="application/octet-stream",
            send_auth=True,
        )
        expect_status("storage upload files bucket", status, (200, 201))

        status, downloaded, _headers = anon.request(
            "GET",
            "/storage/v1/object/public/files/" + quoted_key,
            send_auth=True,
        )
        require(status == 200 and downloaded == payload_bytes, f"storage public download: HTTP {status}")
        passed("storage public download bytes match")

        status, _body, _headers = client_a.request(
            "DELETE",
            "/storage/v1/object/files/" + quoted_key,
            send_auth=True,
        )
        expect_status("storage delete files bucket", status, (200, 204))
        state["storage_deleted"] = True

        log("Tum smoke testleri gecti")
    except SmokeFailure as exc:
        print(f"[smoke] FAIL {exc}", file=sys.stderr)
        exit_code = 1
    finally:
        cleanup()

    return exit_code


if __name__ == "__main__":
    raise SystemExit(main())
