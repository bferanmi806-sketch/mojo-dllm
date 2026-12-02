#!/usr/bin/env python3
"""Restore the evidence file a run shipped over the serial console, and check it.

usage: extract-evidence.py RESULT.txt OUTDIR

RESULT.txt is state/<run>.result.txt, the verified block results.sh saved. It holds one line
`evidence: NAME bytes=N sha256=H encoded=M (xz, base64)` followed by the `EV <base64>` lines. The file is written to
OUTDIR/NAME only when its size, its sha256 and the encoded length all match what the instance said it sent.
Exit 0 written, 1 a check failed or the file is damaged, 2 usage, 3 the block carries no evidence file.
"""

from __future__ import annotations

import base64
import binascii
import hashlib
import lzma
import pathlib
import re
import sys

HEAD = re.compile(r"^evidence: (?P<name>[A-Za-z0-9._-]+) bytes=(?P<bytes>\d+) sha256=(?P<sha>[0-9a-f]{64}) encoded=(?P<enc>\d+) ")


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        print(__doc__, file=sys.stderr)
        return 2
    lines = pathlib.Path(argv[1]).read_text(encoding="ascii", errors="replace").splitlines()
    heads = [m for m in (HEAD.match(line) for line in lines) if m]
    if not heads:
        print("no evidence file in this result (the instance printed none, or it was too big to ship)")
        return 3
    if len(heads) != 1:
        print(f"!! {len(heads)} evidence headers in one result")
        return 1
    head = heads[0]
    body = [line[3:] for line in lines if line.startswith("EV ")]
    text = "".join(body)
    if len(text) != int(head["enc"]) - len(body):
        # `encoded` counts the file as base64 -w 76 wrote it: the characters plus one newline per line
        print(f"!! encoded length {len(text) + len(body)} differs from the announced {head['enc']}")
        return 1
    try:
        data = lzma.decompress(base64.b64decode(text, validate=True))
    except (binascii.Error, lzma.LZMAError, ValueError) as exc:
        print(f"!! cannot decode the evidence: {type(exc).__name__}: {str(exc)[:120]}")
        return 1
    if len(data) != int(head["bytes"]):
        print(f"!! decoded {len(data)} bytes, the instance announced {head['bytes']}")
        return 1
    got = hashlib.sha256(data).hexdigest()
    if got != head["sha"]:
        print(f"!! sha256 {got} differs from the announced {head['sha']}")
        return 1
    out = pathlib.Path(argv[2])
    out.mkdir(parents=True, exist_ok=True)
    target = out / head["name"]
    target.write_bytes(data)
    print(f"wrote {target} ({len(data)} bytes, sha256 {got[:16]}...)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
