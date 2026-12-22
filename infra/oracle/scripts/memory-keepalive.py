#!/usr/bin/env python3
"""Optional memory ballast for Oracle Always Free A1 instances.

Always Free A1 compute can be reclaimed when, over 7 days, the 95th
percentile of CPU, network AND memory utilization are all below 20%.
On a 12 GB shape the memory threshold is ~2.4 GB. A lightly loaded
Supabase stack may sit below that line and look "idle".

This service allocates and touches a fixed anonymous buffer (default
3072 MB) and sleeps forever, keeping steady-state memory utilization
above 20% so the instance is not classified as idle. It does NOT fake
CPU or network load and uses only Always Free RAM.

Usage:
    python3 memory-keepalive.py --mb 3072
"""

from __future__ import annotations

import argparse
import signal
import sys
import time


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--mb", type=int, default=3072, help="Megabytes to hold (default: 3072)")
    args = parser.parse_args()
    if args.mb < 256 or args.mb > 8192:
        print("--mb must be between 256 and 8192", file=sys.stderr)
        return 2

    stop = False

    def handle(_signum, _frame):
        nonlocal stop
        stop = True

    signal.signal(signal.SIGTERM, handle)
    signal.signal(signal.SIGINT, handle)

    size = args.mb * 1024 * 1024
    print(f"[memory-keepalive] allocating {args.mb} MB ballast", flush=True)
    buf = bytearray(size)
    # Touch one byte per 4 KiB page so the pages are actually resident.
    for offset in range(0, size, 4096):
        buf[offset] = 1
    print("[memory-keepalive] ballast resident; sleeping", flush=True)

    while not stop:
        time.sleep(60)
        # Keep the buffer referenced.
        if buf[0] != 1:
            buf[0] = 1

    print("[memory-keepalive] exiting", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
