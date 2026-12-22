#!/usr/bin/env python3
"""Merge KEY=VALUE overrides into an upstream Supabase .env file.

Rules:
  * Existing `KEY=` lines are replaced in place (comments are preserved).
  * Missing keys are appended at the end.
  * Empty override values are skipped so generated secrets/defaults survive.
  * Values are written literally (no shell expansion).

Usage:
    env_update.py <target_env_file> <overrides_file>
"""

from __future__ import annotations

import os
import re
import sys
from pathlib import Path

KEY_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")


def parse_overrides(path: Path) -> list[tuple[str, str]]:
    entries: list[tuple[str, str]] = []
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if "=" not in line:
            raise SystemExit(f"invalid override line (missing '='): {raw!r}")
        key, value = line.split("=", 1)
        key = key.strip()
        value = value.strip()
        if not KEY_RE.match(key):
            raise SystemExit(f"invalid override key: {key!r}")
        if value == "":
            continue
        entries.append((key, value))
    return entries


def merge(target: Path, overrides: list[tuple[str, str]]) -> tuple[int, int]:
    lines = target.read_text(encoding="utf-8").splitlines() if target.exists() else []
    positions: dict[str, int] = {}
    for idx, line in enumerate(lines):
        stripped = line.strip()
        if not stripped or stripped.startswith("#") or "=" not in stripped:
            continue
        key = stripped.split("=", 1)[0].strip()
        positions[key] = idx

    updated = 0
    appended = 0
    for key, value in overrides:
        new_line = f"{key}={value}"
        if key in positions:
            idx = positions[key]
            if lines[idx] != new_line:
                lines[idx] = new_line
                updated += 1
        else:
            lines.append(new_line)
            positions[key] = len(lines) - 1
            appended += 1

    tmp = target.with_name(f".{target.name}.tmp-{os.getpid()}")
    tmp.write_text("\n".join(lines) + "\n", encoding="utf-8")
    # Never widen permissions on the secrets-bearing .env file when replacing it.
    try:
        mode = target.stat().st_mode & 0o777 if target.exists() else 0o600
    except OSError:
        mode = 0o600
    os.chmod(tmp, mode)
    os.replace(tmp, target)
    return updated, appended


def main() -> int:
    if len(sys.argv) != 3:
        print("usage: env_update.py <target_env_file> <overrides_file>", file=sys.stderr)
        return 2
    target = Path(sys.argv[1])
    overrides_path = Path(sys.argv[2])
    if not overrides_path.is_file():
        print(f"overrides file not found: {overrides_path}", file=sys.stderr)
        return 1
    overrides = parse_overrides(overrides_path)
    updated, appended = merge(target, overrides)
    print(f"env_update: {updated} updated, {appended} appended, {len(overrides)} override keys processed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
