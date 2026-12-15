#!/usr/bin/env python3
"""Software verification of the oversampler FIR coefficient values.

Parses the coefficients from rtl/oversampler_fir.sv, interleaves the two
polyphase branches into the equivalent impulse response, and measures the
frequency response against what a 2x interpolation filter should do:
passband flat to ~0.45*Fs_in, -6 dB at Fs_in/2 (input Nyquist), image
rejection above 0.55*Fs_in. Also reports 31/47/63-tap half-band LS
candidates for comparison (see sim/design_fir_coeffs.py).

History: the original 31-tap coefficients had a factor-of-two cutoff error
(-6 dB at 0.254*Fs_in instead of Fs_in/2, found 2026-12-15; MAC arithmetic
itself was exact). They were replaced the same day by the current 47-tap
half-band design: passband -0.13..+0.05 dB to 0.45*Fs_in, -6.02 dB at
Fs_in/2, stopband max -36.8 dB from 0.55*Fs_in, no inverse-sinc boost.
"""
import sys
from pathlib import Path

import numpy as np
from scipy.signal import freqz

sys.path.insert(0, str(Path(__file__).resolve().parent))
from gen_fir_vectors import parse_coeffs  # noqa: E402


def interleave(p0, p1):
    h = []
    for k in range(len(p0)):
        h.append(p0[k])
        if k < len(p1):
            h.append(p1[k])
    return np.array(h) / 2**23


def halfband_ls(ntaps, fp=0.225, fsb=0.275):
    """Half-band interpolation filter (DC gain 2) by weighted least squares.
    Center tap = 1, even-offset taps = 0, odd-offset taps solved for."""
    c = (ntaps - 1) // 2
    offs = list(range(1, c + 1, 2))
    fpass = np.linspace(0, fp, 400)
    fstop = np.linspace(fsb, 0.5, 400)
    a_mat = lambda f: 2 * np.cos(2 * np.pi * np.outer(f, offs))  # noqa: E731
    mat = np.vstack([a_mat(fpass), a_mat(fstop)])
    y = np.concatenate([np.full(len(fpass), 1.0), np.full(len(fstop), -1.0)])
    a, *_ = np.linalg.lstsq(mat, y, rcond=None)
    h = np.zeros(ntaps)
    h[c] = 1.0
    for off, v in zip(offs, a):
        h[c - off] = v
        h[c + off] = v
    return h


def report(h, label):
    w, resp = freqz(h, worN=16384)
    f = w / (2 * np.pi)                      # cycles per output sample
    g = 20 * np.log10(np.abs(resp) / 2 + 1e-15)
    print(f"[{label}] taps={len(h)} phase sums "
          f"{h[0::2].sum():.6f}/{h[1::2].sum():.6f}")
    for fin in (0.1, 0.2, 0.3, 0.4, 0.4535, 0.5, 0.6, 0.8):
        i = np.argmin(abs(f - fin / 2))
        print(f"  {fin:.4f}*Fs_in  {g[i]:7.2f} dB")
    pb, sb = g[f <= 0.225], g[f >= 0.275]
    print(f"  passband <=0.45*Fs_in: {pb.min():.2f}..{pb.max():.2f} dB, "
          f"stopband >=0.55*Fs_in max: {sb.max():.1f} dB")
    for db in (-3, -6):
        i = int(np.argmax(g < db))
        print(f"  {db} dB point: {2 * f[i]:.4f}*Fs_in")
    return g, f


def main():
    p0, p1 = parse_coeffs()
    h = interleave(p0, p1)
    print(f"symmetric={np.allclose(h, h[::-1])} center tap={h[len(h)//2]:.6f} "
          f"(half-band interpolator center should be ~1.0)")
    report(h, "CURRENT RTL coefficients")
    print()
    print("Half-band LS candidates for comparison (47 taps = current RTL):")
    for nt in (31, 47, 63):
        report(halfband_ls(nt), f"half-band LS {nt} taps")


if __name__ == "__main__":
    main()
