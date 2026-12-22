#!/usr/bin/env python3
"""Exact-compare an xfade_unit_tb dump against SlipXfadeModel.

Dump lines: "R" (reset) or
"U <left> <right> <slip> <en> <log2> <out_left> <out_right>" (signed dec).
Exit nonzero on any mismatch.
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "bittrue"))
from model import SlipXfadeModel  # noqa: E402


def main(argv):
    path = argv[1] if len(argv) > 1 else "build/tier0_xfade_dump.txt"
    model = SlipXfadeModel()
    updates = resets = mismatches = 0
    slips = fades = 0
    with open(path) as fh:
        for lineno, line in enumerate(fh, 1):
            parts = line.split()
            if not parts:
                continue
            if parts[0] == "R":
                model.reset()
                resets += 1
                continue
            if parts[0] != "U" or len(parts) != 8:
                print(f"bad line {lineno}: {line!r}")
                return 2
            left, right, slip, en, log2, out_l, out_r = map(int, parts[1:])
            got_l, got_r = model.push(left, right, slip=bool(slip),
                                      en=bool(en), log2_len=log2)
            updates += 1
            slips += slip
            fades += model.last_do_fade
            if (got_l, got_r) != (out_l, out_r):
                mismatches += 1
                if mismatches <= 20:
                    print(f"mismatch line {lineno}: in=({left},{right}) "
                          f"slip={slip} en={en} log2={log2} "
                          f"rtl=({out_l},{out_r}) model=({got_l},{got_r})")
    print(f"check_xfade_dump: updates={updates} resets={resets} "
          f"slips={slips} fade_updates={fades} mismatches={mismatches}")
    return 1 if mismatches else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
