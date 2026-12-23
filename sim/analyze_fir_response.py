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
itself was exact). They were replaced the same day by a 47-tap half-band
design (stopband -36.8 dB), upgraded 2026-12-16 to the current 127-tap
design: passband -0.0003..+0.0002 dB to 20 kHz, -6.02 dB at Fs_in/2,
stopband max -89.3 dB from 24.1 kHz at 44.1 kHz in.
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


def halfband_ls(ntaps, fp=20 / 88.2, fsb=24.1 / 88.2):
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


def halfband_ls_is(ntaps, fp=20 / 88.2, fsb=24.1 / 88.2):
    """Inverse-sinc variant: passband target (pi*f)/sin(pi*f) (ZOH droop
    compensation at the 2x output rate), same half-band constraints.
    Phase 1 stays a pure delay, so only about half the droop is recovered."""
    c = (ntaps - 1) // 2
    offs = list(range(1, c + 1, 2))
    fpass = np.linspace(0, fp, 400)
    fstop = np.linspace(fsb, 0.5, 400)
    gain = np.ones_like(fpass)
    nz = fpass > 0
    gain[nz] = (np.pi * fpass[nz]) / np.sin(np.pi * fpass[nz])
    a_mat = lambda f: 2 * np.cos(2 * np.pi * np.outer(f, offs))  # noqa: E731
    mat = np.vstack([a_mat(fpass), a_mat(fstop)])
    y = np.concatenate([2 * gain - 1, np.full(len(fstop), -1.0)])
    a, *_ = np.linalg.lstsq(mat, y, rcond=None)
    h = np.zeros(ntaps)
    h[c] = 1.0
    for off, v in zip(offs, a):
        h[c - off] = v
        h[c + off] = v
    return h


def precomp_ls(ntaps=15, latch_ratio=2):
    """Input-rate inverse-sinc pre-compensator (symmetric FIR, DC gain ~1).

    Compensating inside the 127-tap half-band cannot work well: the
    half-band constraint H(w) + H(pi-w) = 2 (interpolation scaling) ties
    passband boost to stopband loss at the mirror frequency (24.1 kHz for
    20 kHz at 44.1k in). The former in-stage coeff set recovered only half
    the droop (-0.37 dB residual at 20 kHz) and degrades the stopband
    from -89 dB to -27 dB; full compensation in-stage would give -21 dB.

    A short pre-filter at the input rate has no such constraint: it boosts
    the input spectrum by x/sin(x) (x = pi*f/(latch_ratio*Fs_in)) up to
    20 kHz, cosine-tapered back to unity at Fs_in/2, and the unchanged
    half-band stage keeps its -89 dB image rejection. latch_ratio is the
    DAC latch rate over Fs_in (2 for OS2, 4 for OS4); the two cases need
    separate coefficient sets (sharing one set leaves ~0.56 dB error).
    Coefficients are normalized to Fs_in, so one set covers 44.1/48 kHz.
    """
    c = (ntaps - 1) // 2
    f = np.linspace(0, 0.5, 2000)              # cycles per input sample
    x = np.pi * f / latch_ratio
    desired = np.ones_like(f)
    nz = f > 0
    desired[nz] = x[nz] / np.sin(x[nz])
    target = desired.copy()
    w = np.full_like(f, 20.0)
    fp = 20 / 44.1
    m = f > fp
    t = (f[m] - fp) / (0.5 - fp)
    target[m] = 1 + (desired[m] - 1) * 0.5 * (1 + np.cos(np.pi * t))
    w[m] = 1.0
    a_mat = np.column_stack(
        [np.ones(len(f))] +
        [2 * np.cos(2 * np.pi * f * k) for k in range(1, c + 1)])
    a, *_ = np.linalg.lstsq(a_mat * w[:, None], target * w, rcond=None)
    h = np.zeros(ntaps)
    h[c] = a[0]
    for k in range(1, c + 1):
        h[c - k] = a[k]
        h[c + k] = a[k]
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
    pb, sb = g[f <= 20 / 88.2], g[f >= 24.1 / 88.2]
    print(f"  passband 0-20kHz@44.1k: {pb.min():.4f}..{pb.max():.4f} dB, "
          f"stopband >=24.1kHz max: {sb.max():.1f} dB")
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
    print("Half-band LS candidates for comparison (127 taps = current RTL):")
    for nt in (47, 95, 127):
        report(halfband_ls(nt), f"half-band LS {nt} taps")


if __name__ == "__main__":
    main()
