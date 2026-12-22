#!/usr/bin/env python3
"""Analyze a CAPTURE_SRC=3 jitter-monitor capture.

Input: ila_read.py CSV (columns: index, ch0..ch3 as signed 32-bit words;
the sample word is in ch0). Sample format:
  {period_mck_cycles[15:0], fifo_fill[12:0], mute, valid, slip}

Reports rate offset (ppm vs nominal MCK_PER_BCK*64 cycles/frame),
period jitter (std/min/max in MCK cycles and ns), and FIFO fill range
and trend (margin consumption). Resolution is one MCK cycle.
"""
import argparse
import csv
import statistics
import sys


def load(path):
    rows = []
    with open(path) as f:
        for row in csv.DictReader(f):
            word = int(row["ch0"]) & 0xFFFFFFFF
            rows.append({
                "period": word >> 16,
                "fill": (word >> 3) & 0x1FFF,
                "mute": (word >> 2) & 1,
                "valid": (word >> 1) & 1,
                "slip": word & 1,
            })
    return rows


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("csv")
    ap.add_argument("--mck-per-bck", type=int, default=4)
    ap.add_argument("--fs", type=float, default=44100.0)
    args = ap.parse_args()

    rows = load(args.csv)
    if not rows:
        print("[JITTER] no samples")
        return 1
    periods = [r["period"] for r in rows]
    fills = [r["fill"] for r in rows]
    nominal = args.mck_per_bck * 64
    mean = statistics.mean(periods)
    std = statistics.pstdev(periods) if len(periods) > 1 else 0.0
    mck_ns = 1e9 / (args.fs * args.mck_per_bck * 64)
    offset_ppm = (mean - nominal) / nominal * 1e6
    # Linear fill trend (frames of margin consumed per second).
    n = len(fills)
    slope = ((fills[-1] - fills[0]) / n * args.fs) if n > 1 else 0.0

    print(f"[JITTER] samples={n} nominal_period={nominal} MCK cycles")
    print(f"[JITTER] mean period {mean:.3f} cycles, "
          f"rate offset {offset_ppm:+.1f} ppm "
          f"(source {'slow' if offset_ppm > 0 else 'fast'} vs MCK)")
    print(f"[JITTER] period jitter std {std:.3f} cycles "
          f"({std * mck_ns:.1f} ns), min {min(periods)}, max {max(periods)}")
    print(f"[JITTER] fifo fill min {min(fills)} max {max(fills)} "
          f"first {fills[0]} last {fills[-1]}, "
          f"trend {slope:+.2f} frames/s")
    if slope != 0:
        margin = (4096 - fills[-1]) if slope > 0 else fills[-1]
        print(f"[JITTER] at this trend, buffer margin exhausted in "
              f"~{margin / abs(slope):.1f} s before repeat/drop slip")
    slips = sum(r["slip"] for r in rows)
    print(f"[JITTER] slips in capture: {slips}")
    muted = sum(r["mute"] for r in rows)
    if muted:
        print(f"[JITTER] WARNING {muted} samples while muted")
    return 0


if __name__ == "__main__":
    sys.exit(main())
