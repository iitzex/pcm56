#!/usr/bin/env python3
"""System-level analog estimate: FIR response + DAC zero-order hold.

Combines the digital FIR magnitude response with the PCM56 ZOH sinc droop
at the OS output rate (2*Fs_in) to estimate passband flatness and image
rejection at the analog output (before any reconstruction filter).
"""
import sys
from pathlib import Path

import numpy as np
from scipy.signal import freqz

sys.path.insert(0, str(Path(__file__).resolve().parent))
from gen_fir_vectors import parse_coeffs, parse_precomp  # noqa: E402


def interleave(p0, p1):
    h = []
    for k in range(len(p0)):
        h.append(p0[k])
        if k < len(p1):
            h.append(p1[k])
    return np.array(h) / 2**23


def analyze(label, h, pre=None):
    w, resp = freqz(h, worN=32768)
    if pre is not None:
        # Pre-compensator runs at the input rate: f_in = 2*f_out.
        _, pre_resp = freqz(np.array(pre) / 2**23, worN=2 * w)
        resp = resp * pre_resp
    f_out = w / (2 * np.pi)              # cycles per output sample
    fir_db = 20 * np.log10(np.abs(resp) / 2 + 1e-15)
    zoh = np.sinc(f_out)                 # sin(pi f)/(pi f)
    zoh_db = 20 * np.log10(np.abs(zoh) + 1e-15)
    total = fir_db + zoh_db
    print(f"[{label}]")
    for fin, name in ((0.4535, "20kHz@44.1k"), (0.4167, "20kHz@48k"),
                      (0.2083, "20kHz@96k")):
        i = np.argmin(abs(f_out - fin / 2))
        print(f"  {name}: FIR {fir_db[i]:+.2f} dB, ZOH {zoh_db[i]:+.2f} dB, "
              f"total {total[i]:+.2f} dB")
    pb = total[f_out <= 0.225]
    img = fir_db[f_out >= 0.275]
    # First image of a 20 kHz tone at 44.1k in: 88.2-20=68.2k -> f_out=0.773
    i = np.argmin(abs(f_out - 68.2 / 88.2))
    print(f"  passband total (<=0.45Fs_in): {pb.min():+.2f}..{pb.max():+.2f} dB")
    print(f"  image band FIR max (>=0.55Fs_in): {img.max():.1f} dB")
    print(f"  20kHz first image (68.2k) FIR+ZOH: {total[i]:.1f} dB rel DC")


def main():
    analyze("flat half-band (INVERSE_SINC=0)", interleave(*parse_coeffs()))
    analyze("inverse-sinc precomp OS2 (INVERSE_SINC=1)",
            interleave(*parse_coeffs()), pre=parse_precomp(os4=False))


if __name__ == "__main__":
    main()
