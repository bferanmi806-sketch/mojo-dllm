#!/usr/bin/env python3
"""Pull the newest verified result block of one run out of EC2 console text.

usage: parse-console.py RUN_ID < console.txt

The instance prints its result as lines `DGR <text>` between

    DGR ==== BEGIN <run> ====
    DGR ==== END <run> n=<lines> sha256=<hex> ====

where n and sha256 describe the body (the text after the `DGR ` prefix, one newline per line). The console is
a serial line shared with the kernel, so a copy can arrive with a message glued into it. A copy that does not
verify is skipped; the newest copy that verifies wins. Prints the body and exits 0, or prints nothing and exits 3.
"""

from __future__ import annotations

import hashlib
import re
import sys


def newest_verified(run_id: str, text: str) -> list[str] | None:
    lines = []
    for raw in text.split("\n"):
        raw = raw.rstrip("\r")
        at = raw.find("DGR ")
        lines.append(raw[at:] if at >= 0 else raw)
    begin = f"DGR ==== BEGIN {run_id} ===="
    end = re.compile(r"^DGR ==== END " + re.escape(run_id) + r" n=(\d+) sha256=([0-9a-f]{64}) ====$")
    for i in range(len(lines) - 1, -1, -1):
        m = end.match(lines[i])
        if not m:
            continue
        n, want = int(m.group(1)), m.group(2)
        j = i - 1
        while j >= 0 and lines[j] != begin:
            if lines[j].startswith("DGR ==== END "):
                j = -1
                break
            j -= 1
        if j < 0:
            continue
        chunk = lines[j + 1 : i]
        if len(chunk) != n or any(not c.startswith("DGR ") for c in chunk):
            continue
        body = [c[4:] for c in chunk]
        if hashlib.sha256(("\n".join(body) + "\n").encode()).hexdigest() == want:
            return body
    return None


def main(argv: list[str]) -> int:
    if len(argv) != 2 or not re.fullmatch(r"[A-Za-z0-9._-]+", argv[1]):
        print("usage: parse-console.py RUN_ID < console.txt", file=sys.stderr)
        return 2
    body = newest_verified(argv[1], sys.stdin.read())
    if body is None:
        return 3
    sys.stdout.write("\n".join(body) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
