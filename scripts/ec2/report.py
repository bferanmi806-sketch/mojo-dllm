#!/usr/bin/env python3
"""Metrics of mojo-dllm's canvas logits against the llama.cpp reference, one line per case and variant.

usage: report.py OUTDIR REPO_ROOT [caseN]

OUTDIR is build/dg-parity/<model>. The numbers come from bench/parity.dg_metrics, the same function the
comparison uses, plus the reference's own spread recorded in case.json. A missing output is a
printed line, not a skipped one. Exit 1 when any line starts with `!!`.
"""

from __future__ import annotations

import json
import pathlib
import sys

import numpy as np


def main(argv: list[str]) -> int:
    if len(argv) not in (3, 4):
        print("usage: report.py OUTDIR REPO_ROOT [caseN]", file=sys.stderr)
        return 2
    out, root = pathlib.Path(argv[1]), pathlib.Path(argv[2])
    only = argv[3] if len(argv) == 4 else None
    sys.path.insert(0, str(root / "bench"))
    import parity

    bad = 0
    cases = sorted(p for p in out.glob("case*") if only in (None, p.name))
    if not cases:
        print(f"!! no case folders under {out}" + (f" named {only}" if only else ""))
        return 1
    for case in cases:
        meta = json.loads((case / "case.json").read_text())
        vocab = meta["n_vocab"]
        for v in parity.DG_VARIANTS:
            ref, mojo = case / f"{v}.ref.f32", case / f"{v}.mojo.f32"
            if not mojo.is_file():
                print(f"!! {case.name} {v}: no mojo output")
                bad += 1
                continue
            try:
                a = np.fromfile(mojo, dtype="<f4").reshape(-1, vocab)
                b = np.fromfile(ref, dtype="<f4").reshape(-1, vocab)
                m = parity.dg_metrics(a, b, 0)
            except Exception as exc:  # report it, keep going: one bad pair must not hide the others
                print(f"!! {case.name} {v}: {type(exc).__name__}: {str(exc)[:160]}")
                bad += 1
                continue
            keep = {k: (round(x, 6) if isinstance(x, float) else x) for k, x in m.items() if not isinstance(x, (list, dict))}
            print(f"{case.name} {v}: {keep}")
        for label, x in meta.get("ref_spread", {}).items():
            print(f"{case.name} reference vs itself, {label}: min_cosine={x.get('min_cosine')} max_rel_rms={x.get('max_rel_rms')}")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
