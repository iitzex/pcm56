#!/usr/bin/env python3
"""Stimulus for the top-level oversampling test (sim/os_top_tb.sv).

Layout (input frames at Fs):
  0..19     zero (flush / startup)
  20..319   pseudo-random, 0.7 FS (exact sequence comparison)
  320..519  sine 0.10*Fs, 0.5 FS (gain measurement)
  520..719  sine 0.40*Fs, 0.5 FS (gain measurement, near Nyquist)
  720..779  zero (flush)
Right channel is the inverted left channel throughout, which also checks
channel separation. File format: count, then L R hex words per frame.
"""
import math
import random
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
FS = (1 << 23) - 1


def build():
    frames = [(0, 0)] * 20
    rng = random.Random(20261215)
    amp = int(0.7 * FS)
    for _ in range(300):
        v = rng.randint(-amp, amp)
        frames.append((v, -v))
    for freq in (0.10, 0.40):
        for i in range(200):
            v = int(0.5 * FS * math.sin(2 * math.pi * freq * i))
            frames.append((v, -v))
    frames += [(0, 0)] * 60
    return frames


def main():
    out = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "build" / "os_stimulus.hex"
    frames = build()
    out.parent.mkdir(parents=True, exist_ok=True)
    with out.open("w") as f:
        f.write(f"{len(frames):06x}\n")
        for left, right in frames:
            f.write(f"{left & 0xFFFFFF:06x}\n{right & 0xFFFFFF:06x}\n")
        for _ in range(4096 * 2 - len(frames) * 2):
            f.write("000000\n")
    print(f"[OS] wrote {len(frames)} stimulus frames to {out}")


if __name__ == "__main__":
    main()
