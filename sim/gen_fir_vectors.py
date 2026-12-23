#!/usr/bin/env python3
"""Golden model + stimulus generator for oversampler_fir.

Coefficients are parsed from rtl/oversampler_fir.sv (source of truth), so this
verifies the RTL arithmetic/scheduling/saturation against exact integer math,
not the coefficient values themselves. Coefficient sanity (per-phase DC gain,
symmetry, frequency response) is reported separately below.

Vector file format (hex, one 24-bit word per line):
  line 0: frame count
  per frame: left_in right_in exp_phase0_l exp_phase0_r exp_phase1_l exp_phase1_r
"""
import cmath
import math
import random
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RTL = ROOT / "rtl" / "oversampler_fir.sv"
MAX24 = (1 << 23) - 1
MIN24 = -(1 << 23)


def _parse_table(name, idx_bits):
    text = RTL.read_text()
    body = re.search(rf"function automatic logic signed \[24:0\] {name};(.*?)endfunction",
                     text, re.S).group(1)
    vals = {}
    for idx, expr in re.findall(rf"{idx_bits}'d(\d+):\s*\w+ = ([^;]+);", body):
        expr = expr.strip()
        m = re.fullmatch(r"25'sd0 - 25'sd(\d+)", expr)
        if m:
            vals[int(idx)] = -int(m.group(1))
        else:
            vals[int(idx)] = int(re.fullmatch(r"25'sd(\d+)", expr).group(1))
    return [vals[i] for i in sorted(vals)]


def parse_coeffs():
    """127-tap half-band phase-0/phase-1 Q1.23 coefficients from RTL."""
    return _parse_table("coeff_p0", 6), _parse_table("coeff_p1", 6)


def parse_precomp(os4=False):
    """15-tap inverse-sinc pre-compensator Q1.23 coefficients from RTL.

    os4=False: OS2 latch-rate set (coeff_pre_os2); True: OS4 set.
    """
    coeffs = _parse_table("coeff_pre_os4" if os4 else "coeff_pre_os2", 4)
    assert len(coeffs) == 15, coeffs
    return coeffs


def sat_trunc(accum):
    shifted = accum >> 23  # arithmetic shift = floor, matches RTL val[55:23]
    return max(MIN24, min(MAX24, shifted))


def golden(frames, p0, p1):
    depth = max(len(p0), len(p1))
    hist_l, hist_r = [0] * depth, [0] * depth
    out = []
    for left, right in frames:
        hist_l = [left] + hist_l[:-1]
        hist_r = [right] + hist_r[:-1]
        out.append((
            sat_trunc(sum(c * x for c, x in zip(p0, hist_l))),
            sat_trunc(sum(c * x for c, x in zip(p0, hist_r))),
            sat_trunc(sum(c * x for c, x in zip(p1, hist_l))),
            sat_trunc(sum(c * x for c, x in zip(p1, hist_r))),
        ))
    return out


def stimulus(p0, p1):
    frames = []
    frames += [(0, 0)] * 70                                   # flush / zero state
    frames += [(0x400000, -0x400000)] + [(0, 0)] * 70         # impulse both signs
    frames += [(MAX24, MIN24)] * 70                           # DC full scale
    frames += [(0x600000 if i % 2 == 0 else -0x600000,
                -0x600000 if i % 2 == 0 else 0x600000) for i in range(70)]  # Nyquist
    frames += [(i * 0x10000 - 0x400000, 0x400000 - i * 0x10000) for i in range(32)]  # ramp
    # Saturation-directed: history aligned with coefficient signs at the last frame
    neg = lambda v: max(MIN24, min(MAX24, -v))  # -MIN24 is not representable
    for coeffs in (p0, p1):
        seq = [(MAX24 if c >= 0 else MIN24) for c in reversed(coeffs)]
        frames += [(x, neg(x)) for x in seq] + [(0, 0)] * 4
        frames += [(neg(x), x) for x in seq] + [(0, 0)] * 4
    rng = random.Random(20261215)
    frames += [(rng.randint(MIN24, MAX24), rng.randint(MIN24, MAX24))
               for _ in range(256)]                           # full-scale random
    frames += [(rng.randint(-0x1000, 0x1000), rng.randint(-0x1000, 0x1000))
               for _ in range(64)]                            # small-signal random
    frames += [(1, -1), (-1, 1), (0, 0)] * 8                  # LSB level
    return frames


def report_response(p0, p1):
    h = []
    for k in range(len(p0)):
        h.append(p0[k])
        if k < len(p1):
            h.append(p1[k])
    print(f"[FIR] taps={len(h)} symmetric={h == h[::-1]} "
          f"phase0 DC gain={sum(p0)/2**23:.6f} phase1 DC gain={sum(p1)/2**23:.6f}")
    print("[FIR] response rel. DC (freq as fraction of input Fs):")
    for f_in in (0.0, 0.1, 0.2, 0.3, 0.4, 0.4535, 0.5):
        f_out = f_in / 2.0
        resp = sum(c * cmath.exp(-2j * math.pi * f_out * i)
                   for i, c in enumerate(h)) / 2**23
        db = 20 * math.log10(abs(resp) / 2) if abs(resp) > 0 else -999.0
        print(f"[FIR]   f={f_in:.4f}*Fs_in  {db:7.2f} dB")


def main():
    out_path = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "build" / "fir_vectors.hex"
    p0, p1 = parse_coeffs()
    assert len(p0) == 64 and len(p1) == 63, (len(p0), len(p1))
    report_response(p0, p1)
    frames = stimulus(p0, p1)
    assert all(MIN24 <= v <= MAX24 for frame in frames for v in frame)
    expected = golden(frames, p0, p1)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    with out_path.open("w") as f:
        f.write(f"{len(frames):06x}\n")
        for (left, right), exp in zip(frames, expected):
            for word in (left, right, *exp):
                f.write(f"{word & 0xFFFFFF:06x}\n")
        for _ in range(4096 * 6 - len(frames) * 6):  # pad to TB array size
            f.write("000000\n")
    print(f"[FIR] wrote {len(frames)} frames to {out_path}")


if __name__ == "__main__":
    main()
