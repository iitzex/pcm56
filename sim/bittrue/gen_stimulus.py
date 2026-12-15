#!/usr/bin/env python3
"""Stimulus for the bit-true stage comparison (stage_dump_tb.sv).

Segments exercise each stage differently; L/R are independent (not just
inverted) so channel swaps are caught. Writes build/bittrue/stimulus.hex
(count, then L R 24-bit hex words) and stimulus.csv (idx L R, signed).
"""
import math
import random
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
MAX24 = (1 << 23) - 1
MIN24 = -(1 << 23)


def build(random_frames=300, seed=20261215):
    frames = []
    frames += [(0, 0)] * 30                                   # startup/flush
    frames += [(0x400000, 0)] + [(0, 0)] * 30                 # impulse L only
    frames += [(0, -0x400000)] + [(0, 0)] * 30                # impulse R only
    frames += [(MAX24, MIN24)] * 30                           # DC full scale
    frames += [(MIN24, MAX24)] * 30
    frames += [(1, -1), (-1, 1), (255, -255), (-256, 256)] * 8   # LSB level
    rng = random.Random(seed)
    frames += [(rng.randint(MIN24, MAX24), rng.randint(MIN24, MAX24))
               for _ in range(random_frames)]                 # full-range random
    for i in range(200):                                      # sine, indep. phase
        frames.append((int(0.9 * MAX24 * math.sin(2 * math.pi * 0.07 * i)),
                       int(0.9 * MAX24 * math.sin(2 * math.pi * 0.13 * i + 1.0))))
    frames += [(0, 0)] * 60                                   # flush
    return frames


def main():
    out_dir = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "build" / "bittrue"
    random_frames = int(sys.argv[2]) if len(sys.argv) > 2 else 300
    seed = int(sys.argv[3]) if len(sys.argv) > 3 else 20261215
    out_dir.mkdir(parents=True, exist_ok=True)
    frames = build(random_frames, seed)
    with (out_dir / "stimulus.hex").open("w") as f:
        f.write(f"{len(frames):06x}\n")
        for left, right in frames:
            f.write(f"{left & 0xFFFFFF:06x}\n{right & 0xFFFFFF:06x}\n")
        for _ in range(max(0, 32768 * 2 - len(frames) * 2)):
            f.write("000000\n")
    with (out_dir / "stimulus.csv").open("w") as f:
        f.write("idx left right\n")
        for i, (left, right) in enumerate(frames):
            f.write(f"{i} {left} {right}\n")
    print(f"[BITTRUE] wrote {len(frames)} stimulus frames to {out_dir}")


if __name__ == "__main__":
    main()
