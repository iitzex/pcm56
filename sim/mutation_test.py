#!/usr/bin/env python3
"""Mutation test: inject known faults, verify the test suite catches each.

Each mutation is applied in place, the relevant test is run and must FAIL,
then the file is restored byte-for-byte. Run via `make sim_mutation`
(toolchain overrides are inherited from the environment).
"""
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

MUTATIONS = [
    ("FIR coefficient typo",
     "rtl/oversampler_fir.sv", "25'sd5334517", "25'sd5334518",
     ["make", "sim_coeff"]),
    ("DSP truncation off by one",
     "rtl/audio_dsp.sv", "sat_l[IN_WIDTH-1 : TRUNC_BITS]",
     "sat_l[IN_WIDTH-1 : TRUNC_BITS-1]",
     ["make", "sim_bittrue"]),
    ("LE window shortened",
     "rtl/pcm56_transmitter.sv", "(bit_cnt_i <  6'd1  + WIDTH[5:0])",
     "(bit_cnt_i <  6'd1  + WIDTH[5:0] - 6'd1)",
     ["make", "sim_bittrue"]),
    ("FIFO high watermark wrong",
     "rtl/i2s_top.sv", "FIFO_HI_WM = FIFO_DEPTH * 3 / 4",
     "FIFO_HI_WM = FIFO_DEPTH * 7 / 8",
     ["make", "sim_drift"]),
    ("FIFO prefill not centered",
     "rtl/i2s_top.sv", "FIFO_PREFILL_EFF = (FIFO_PREFILL < 0) ? FIFO_CENTER",
     "FIFO_PREFILL_EFF = (FIFO_PREFILL < 0) ? FIFO_CENTER / 4",
     ["make", "sim_drift"]),
]


def main():
    env = dict(os.environ)
    ok = True
    for name, rel, old, new, cmd in MUTATIONS:
        path = ROOT / rel
        original = path.read_text()
        if old not in original:
            print(f"[MUTATION] SKIP {name}: pattern not found in {rel}")
            ok = False
            continue
        try:
            path.write_text(original.replace(old, new, 1))
            proc = subprocess.run(cmd, cwd=ROOT, env=env,
                                  capture_output=True, text=True, timeout=600)
            caught = proc.returncode != 0
            print(f"[MUTATION] {'PASS' if caught else 'FAIL'}: {name} "
                  f"({'caught' if caught else 'NOT caught'} by {' '.join(cmd)})")
            ok = ok and caught
        finally:
            path.write_text(original)
    print(f"[MUTATION] {'PASS: all mutations caught' if ok else 'FAIL'}")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
