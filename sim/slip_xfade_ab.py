#!/usr/bin/env python3
"""Slip crossfade A/B: click metric vs fade length, freq, slip type.

Mirrors rtl/slip_xfade.sv exactly (linear extrapolation blend, k=1..L).
Metric: max |second difference| in +-200 samples around the slip
(discontinuity/click proxy), plus RMS error vs the unslipped signal
over the 10 ms after the slip. Lower is better for both.
"""
import numpy as np

FS = 44100.0

def run(freq, amp, slip, log2_len, phase=0.7):
    n = 8820
    t = np.arange(n + 2) / FS
    x = amp * np.sin(2 * np.pi * freq * t + phase)
    at = 4410
    y = x[:n].copy()
    if slip == "repeat":      # one sample repeated, stream delayed by 1
        y[at:] = x[at - 1:n - 1]
    else:                     # drop: one sample skipped, stream advanced
        y[at:] = x[at + 1:n + 1]
    if log2_len:
        length = 1 << log2_len
        anchor, slope = y[at - 1], y[at - 1] - y[at - 2]
        for k in range(1, length + 1):
            old = anchor + slope * k
            y[at + k - 1] = old + (y[at + k - 1] - old) * k / length
    seg = y[at - 5:at + 200]
    click = np.max(np.abs(np.diff(seg, 2)))
    # reference: same slipped stream without fade is the "true" post-slip
    # signal; RMS error of fade vs that stream over 10 ms
    ref = x[:n].copy()
    if slip == "repeat":
        ref[at:] = x[at - 1:n - 1]
    else:
        ref[at:] = x[at + 1:n + 1]
    err = np.sqrt(np.mean((y[at:at + 441] - ref[at:at + 441]) ** 2))
    return click, err

def main():
    print("slip_xfade A/B (amp -6 dBFS; click=max|d2| FS, err=10ms RMS vs slipped stream)")
    for slip in ("repeat", "drop"):
        print(f"\n{slip}:")
        print("  freq    " + "".join(f"  log2={l}: click/err   " for l in (0, 2, 3, 4)))
        for freq in (100, 1000, 6500, 15000):
            cells = []
            for l in (0, 2, 3, 4):
                # worst click over 8 phases
                clicks, errs = zip(*(run(freq, 0.5, slip, l, ph)
                                     for ph in np.linspace(0, 2*np.pi, 8, endpoint=False)))
                cells.append(f"{max(clicks):.5f}/{np.mean(errs):.5f}")
            print(f"  {freq:6d}  " + "  ".join(cells))

if __name__ == "__main__":
    main()
