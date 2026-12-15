#!/usr/bin/env python3
"""Check decoded top-level OS output against the FIR golden model.

Expected stream: per input frame, phase0 then phase1 FIR outputs (24-bit),
quantized to 16-bit by floor(/256). The audio_dsp stage adds TPDF dither and
1st-order error feedback, so decoded samples may differ by a few 16-bit LSB;
anything larger indicates a scheduling/alignment/arithmetic problem.
Pipeline lag (FIFO fill + FIR + TX) is found by search, not assumed.
Also measures sine gain at 0.10*Fs and 0.40*Fs in the decoded stream.
"""
import cmath
import math
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from gen_fir_vectors import parse_coeffs, golden  # noqa: E402
from gen_os_stimulus import build as build_stimulus  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
TOL_LSB = 3


def main():
    decoded_path = ROOT / "build" / "os_decoded.txt"
    decoded = [tuple(map(int, line.split()))
               for line in decoded_path.read_text().splitlines() if line.strip()]
    frames = build_stimulus()
    p0, p1 = parse_coeffs()
    expected24 = golden(frames, p0, p1)

    # Interleaved expected 16-bit stream: phase0, phase1, phase0, phase1, ...
    exp_l, exp_r = [], []
    for ph0_l, ph0_r, ph1_l, ph1_r in expected24:
        exp_l += [ph0_l >> 8, ph1_l >> 8]
        exp_r += [ph0_r >> 8, ph1_r >> 8]

    # Search lag over the random segment (input frames 40..300 -> OS 80..600)
    best = None
    for lag in range(0, 80):
        errs = []
        for i in range(80, 600):
            j = i + lag
            if j >= len(decoded):
                break
            errs.append(decoded[j][0] - exp_l[i])
            errs.append(decoded[j][1] - exp_r[i])
        if not errs:
            continue
        rms = math.sqrt(sum(e * e for e in errs) / len(errs))
        if best is None or rms < best[1]:
            best = (lag, rms, max(abs(e) for e in errs))
    lag, rms, max_err = best
    print(f"[OS] lag={lag} OS samples ({lag/2:.1f} input frames), "
          f"random-segment error RMS={rms:.3f} LSB16, max={max_err} LSB16")

    failures = 0
    if max_err > TOL_LSB:
        print(f"[OS] FAIL: max error {max_err} > {TOL_LSB} LSB16")
        failures += 1

    # Sine gain segments: input frames 320..519 (0.10 Fs), 520..719 (0.40 Fs).
    # Use steady-state middle 100 input frames = 200 OS samples.
    for label, start_frame, freq_in in (("0.10*Fs", 370, 0.10),
                                        ("0.40*Fs", 570, 0.40)):
        start = start_frame * 2 + lag
        seg = [decoded[start + i][0] for i in range(200)]
        f_out = freq_in / 2.0
        phasor = sum(v * cmath.exp(-2j * math.pi * f_out * i)
                     for i, v in enumerate(seg)) * 2 / len(seg)
        amp = abs(phasor)
        in_amp = 0.5 * 32767
        gain_db = 20 * math.log10(amp / in_amp)
        print(f"[OS] sine {label}: decoded amp={amp:.0f} LSB16, "
              f"gain={gain_db:.2f} dB rel. input amplitude")

    if failures:
        sys.exit(1)
    print("[OS] PASS: decoded stream matches FIR golden within dither tolerance")


if __name__ == "__main__":
    main()
