#!/usr/bin/env python3
"""Convert an ecp5-JTAGG ILA capture CSV to bit-true stage format and
optionally compare it against the software model.

Capture flow on the board (see pcm56_ila_top.sv):
  ../../ecp5/ecp5-JTAGG/host/ila_read.py --channels 5 --out cap.csv
  python3 sim/hil/ila_capture_to_stage.py cap.csv --src 0 \
      --stimulus build/bittrue/stimulus.csv

--src matches CAPTURE_SRC: 0 = {dspL,dspR} 16-bit pair,
1 = {stageL[23:0],fill[7:0]}, 2 = {dsp_inL[23:0],flags}.
With --stimulus, the captured dsp_out sequence is compared against
FirModel+DspModel fed the stimulus, with lag search and +-2 LSB16
tolerance (on-board dither phase is not predictable from power-up).
"""
import argparse
import csv
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "sim" / "bittrue"))
from model import DspModel, FirModel, Os4CascadeModel  # noqa: E402


def s16(v):
    return v - 0x10000 if v >= 0x8000 else v


def s24(v):
    return v - 0x1000000 if v >= 0x800000 else v


def decode(words, src):
    if src == 0:
        return [(s16(w >> 16), s16(w & 0xFFFF)) for w in words]
    return [(s24(w >> 8), w & 0xFF) for w in words]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("capture", help="ila_read.py CSV (index,word,trigger)")
    ap.add_argument("--src", type=int, default=0, choices=(0, 1, 2))
    ap.add_argument("--out", help="write stage txt (idx L R) here")
    ap.add_argument("--stimulus", help="stimulus.csv for model comparison (src 0)")
    ap.add_argument("--os4", action="store_true",
                    help="capture is the OS4 (4x) stream: compare against the "
                         "stage1+stage2 cascade model instead of stage 1 only")
    ap.add_argument("--tol", type=int, default=2,
                    help="max abs sample diff in LSB16 (default 2)")
    args = ap.parse_args()

    words = []
    with open(args.capture) as f:
        for row in csv.DictReader(f):
            words.append(int(row["word"], 16))
    seq = decode(words, args.src)
    print(f"[HIL] decoded {len(seq)} samples from {args.capture} (src={args.src})")
    if args.out:
        with open(args.out, "w") as f:
            for i, (a, b) in enumerate(seq):
                f.write(f"{i} {a} {b}\n")
        print(f"[HIL] wrote {args.out}")

    if args.stimulus:
        if args.src != 0:
            print("[HIL] model comparison only for --src 0")
            return 1
        stim = []
        with open(args.stimulus) as f:
            for row in csv.DictReader(f, delimiter=" "):
                stim.append((int(row["left"]), int(row["right"])))
        fir = Os4CascadeModel() if args.os4 else FirModel()
        dsp = DspModel()
        expected = []
        for left, right in stim:
            for phase in fir.push(left, right):
                expected.append(dsp.push(*phase))
        best = None
        for lag in range(0, len(expected)):
            pairs = [(expected[i + lag], seq[i])
                     for i in range(min(len(seq), len(expected) - lag))]
            if len(pairs) < 50:
                continue
            bad = sum(1 for e, a in pairs
                      if abs(e[0] - a[0]) > args.tol or abs(e[1] - a[1]) > args.tol)
            maxdiff = max(max(abs(e[0] - a[0]), abs(e[1] - a[1]))
                          for e, a in pairs)
            if best is None or bad < best[0]:
                best = (bad, lag, len(pairs), maxdiff)
        bad, lag, n, maxdiff = best
        ok = bad == 0
        print(f"[HIL] {'PASS' if ok else 'FAIL'}: compared={n} lag={lag} "
              f"out_of_tolerance={bad} max_abs_diff={maxdiff} LSB16 "
              f"(tol {args.tol}{' OS4' if args.os4 else ''})")
        return 0 if ok else 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
