#!/usr/bin/env python3
"""Check decoded top-level OS4 output against the cascade golden model.

Expected stream: stage-1 A127 outputs interleaved phase0,phase1 (2Fs)
feed the 23-tap stage-2 half-band; per stage-2 input m the stream
order is phase0(m) then phase1(m) = x[m-5] (4Fs). Stage-2 coefficients
are parsed from rtl/oversampler2_fir.sv (source of truth), arithmetic
is exact integer (MAC, arithmetic shift, saturation) like the RTL.
The audio_dsp stage adds TPDF dither + 1st-order error feedback, so
decoded samples may differ by a few 16-bit LSB; anything larger
indicates a scheduling/alignment/arithmetic problem (in particular,
sampling the raw stage-2 register phase1-first would swap every
adjacent pair and blow the random-segment error far past tolerance).
Pipeline lag (FIFO fill + FIRs + TX) is found by search, not assumed.
Also measures sine gain at 0.10*Fs and 0.40*Fs in the decoded stream.
"""
import cmath
import math
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from gen_fir_vectors import parse_coeffs, parse_precomp, golden, sat_trunc  # noqa: E402
from gen_os_stimulus import build as build_stimulus  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
TOL_LSB = 3


def parse_stage2_coeffs():
    text = (ROOT / "rtl" / "oversampler2_fir.sv").read_text()
    body = re.search(r"function automatic logic signed \[24:0\] coeff_p0;"
                     r"(.*?)endfunction", text, re.S).group(1)
    vals = {}
    for idx, expr in re.findall(r"4'd(\d+):\s*\w+ = ([^;]+);", body):
        expr = expr.strip()
        m = re.fullmatch(r"25'sd0 - 25'sd(\d+)", expr)
        vals[int(idx)] = -int(m.group(1)) if m else \
            int(re.fullmatch(r"25'sd(\d+)", expr).group(1))
    coeffs = [vals[i] for i in sorted(vals)]
    assert len(coeffs) == 12, coeffs
    return coeffs


def cascade_expected(frames):
    """Return (exp_l, exp_r) 16-bit streams at 4Fs."""
    p0, p1 = parse_coeffs()
    # os4_top_tb sets INVERSE_SINC=1: apply the OS4 pre-compensator
    # (15-tap, sat_trunc, zero pre-history) ahead of the half-band.
    pre = parse_precomp(os4=True)
    hist_l, hist_r = [0] * 15, [0] * 15
    comp = []
    for left, right in frames:
        hist_l = [left] + hist_l[:-1]
        hist_r = [right] + hist_r[:-1]
        comp.append((sat_trunc(sum(c * x for c, x in zip(pre, hist_l))),
                     sat_trunc(sum(c * x for c, x in zip(pre, hist_r)))))
    stage1 = golden(comp, p0, p1)
    in_l, in_r = [], []
    for ph0_l, ph0_r, ph1_l, ph1_r in stage1:
        in_l += [ph0_l, ph1_l]
        in_r += [ph0_r, ph1_r]
    c2 = parse_stage2_coeffs()
    exp = []
    for stream in (in_l, in_r):
        out = []
        for m in range(len(stream)):
            acc = sum(c * (stream[m - k] if m >= k else 0)
                      for k, c in enumerate(c2))
            out.append(sat_trunc(acc) >> 8)          # phase0(m)
            out.append((stream[m - 5] if m >= 5 else 0) >> 8)  # phase1(m)
        exp.append(out)
    return exp


def main():
    decoded_path = ROOT / "build" / "os4_decoded.txt"
    decoded = [tuple(map(int, line.split()))
               for line in decoded_path.read_text().splitlines() if line.strip()]
    frames = build_stimulus()
    exp_l, exp_r = cascade_expected(frames)

    # Search lag over the random segment (input frames 40..300 -> OS4
    # samples 160..1200).
    best = None
    for lag in range(0, 160):
        errs = []
        for i in range(160, 1200):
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
    print(f"[OS4] lag={lag} OS4 samples ({lag/4:.2f} input frames), "
          f"random-segment error RMS={rms:.3f} LSB16, max={max_err} LSB16")

    failures = 0
    if max_err > TOL_LSB:
        print(f"[OS4] FAIL: max error {max_err} > {TOL_LSB} LSB16")
        failures += 1

    # Sine gain segments: input frames 320..519 (0.10 Fs), 520..719
    # (0.40 Fs). Use steady-state middle 100 input frames = 400 samples.
    for label, start_frame, freq_in in (("0.10*Fs", 370, 0.10),
                                        ("0.40*Fs", 570, 0.40)):
        start = start_frame * 4 + lag
        seg = [decoded[start + i][0] for i in range(400)]
        f_out = freq_in / 4.0
        phasor = sum(v * cmath.exp(-2j * math.pi * f_out * i)
                     for i, v in enumerate(seg)) * 2 / len(seg)
        amp = abs(phasor)
        in_amp = 0.5 * 32767
        gain_db = 20 * math.log10(amp / in_amp)
        print(f"[OS4] sine {label}: decoded amp={amp:.0f} LSB16, "
              f"gain={gain_db:.2f} dB rel. input amplitude")

    if failures:
        sys.exit(1)
    print("[OS4] PASS: decoded stream matches cascade golden within "
          "dither tolerance")


if __name__ == "__main__":
    main()
