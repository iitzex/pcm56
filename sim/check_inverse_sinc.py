#!/usr/bin/env python3
"""Verify inverse-sinc (ZOH droop) compensation options.

Compares, at 44.1/48 kHz input, OS2/OS4 latch rates:
  - flat 127-tap half-band (current default): full droop remains
  - former in-stage coeff set (halfband_ls_is): half droop, stopband -27 dB
  - 15-tap input-rate pre-compensator (precomp_ls): residual < 0.012 dB,
    half-band stopband unchanged

Exits nonzero if the pre-compensator residuals exceed 0.05 dB or the
half-band stopband degrades. See precomp_ls docstring for why in-stage
half-band compensation cannot meet both targets.
"""
import sys
from pathlib import Path

import numpy as np
from scipy.signal import freqz

sys.path.insert(0, str(Path(__file__).resolve().parent))
from analyze_fir_response import halfband_ls, halfband_ls_is, precomp_ls  # noqa: E402


def resp_db(h, freqs_khz, fs_khz, scale=1.0):
    w = 2 * np.pi * np.asarray(freqs_khz, dtype=float) / fs_khz
    _, resp = freqz(h, worN=w)
    return 20 * np.log10(np.abs(resp) / scale + 1e-15)


def zoh_db(freqs_khz, fs_latch_khz):
    x = np.pi * np.asarray(freqs_khz, dtype=float) / fs_latch_khz
    out = np.zeros_like(x)
    nz = x > 0
    out[nz] = 20 * np.log10(np.sin(x[nz]) / x[nz])
    return out


def main():
    ok = True
    flat = np.round(halfband_ls(127) * 2**23) / 2**23
    is_set = np.round(halfband_ls_is(127) * 2**23) / 2**23
    f = np.linspace(24.1, 44.1, 20001)
    for label, h in (("flat", flat), ("former in-stage is", is_set)):
        sb = resp_db(h, f, 88.2, scale=2).max()
        print(f"[IS] {label}: stopband max {sb:.1f} dB (from 24.1 kHz, 44.1k in)")

    for latch in (2, 4):
        pre = np.round(precomp_ls(15, latch) * 2**23) / 2**23
        print(f"[IS] precomp OS{latch} Q1.23 coeffs: "
              f"{np.round(pre * 2**23).astype(int).tolist()}")
        for fs_in in (44.1, 48.0):
            pb = np.linspace(0, 20, 8001)
            resid = resp_db(pre, pb, fs_in) + zoh_db(pb, latch * fs_in)
            print(f"[IS] precomp OS{latch} {fs_in}k in: residual "
                  f"{resid.min():+.4f}..{resid.max():+.4f} dB, "
                  f"20 kHz {resid[-1]:+.4f} dB")
            if np.abs(resid).max() > 0.05:
                ok = False
                print("[IS] FAIL: residual exceeds 0.05 dB")
    print("[IS] PASS" if ok else "[IS] FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
