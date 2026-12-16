#!/usr/bin/env python3
"""Quantify software-only PCM56 compensations with the calibrated
behavioral THD model (your_files/pcm56-jtagg-soft-verify/thd_model.py).

Each variant uses the SAME DAC instance per seed; compensation
coefficients are derived from that instance's true parameters (the
"perfect measurement" bound), then scaled 0.5x/1.5x/wrong-sign for
sensitivity. Quantizer mirrors rtl/audio_dsp.sv: truncating, TPDF
dither +-1 LSB16, error feedback e=yq-w, sign-offset/gain/glitch
predistortion before quantization.

This is a model, not a bench measurement. Absolute THD carries the
model calibration; deltas between variants on identical instances are
the deliverable.
"""
import sys
from pathlib import Path

import numpy as np
from scipy import signal

sys.path.insert(0, str(Path.home() / "workspace/your_files/pcm56-jtagg-soft-verify"))
import thd_model as tm  # noqa: E402

P = dict(tm.PARAMS)
LEVELS = [0, -20, -60, -90]
SEEDS = (1, 2, 3, 4)
FREQ = 1000.0


def dac_coeffs(dac, fs_dac):
    """True compensation coefficients for this DAC instance (LSB16 units)."""
    w = dac.weights                      # bit15..bit0 weights in LSB
    step = w[0] - w[1:].sum()            # major-carry step, ideal 1 LSB
    off = (step - 1.0) / 2.0             # E/2
    # per-half gain error from static endpoints
    out_pos = dac.output_fs(np.array([32767]))[0] * 32768
    out_neg = dac.output_fs(np.array([-32768]))[0] * 32768
    gain_pos = -(out_pos - 32767) / 32767
    gain_neg = -(out_neg + 32768) / 32768
    glitch = P["glitch_area_fs_s"] * P["glitch_scale"] * fs_dac * 32768
    return off, gain_pos, gain_neg, glitch


def quantize_comp(x, rng, off=0.0, gain_pos=0.0, gain_neg=0.0, glitch=0.0,
                  dither_scale=1.0, ns_coeff=1.0):
    """Mirror rtl/audio_dsp.sv (truncating quantizer, LSB16 units)."""
    codes = np.empty(len(x), dtype=np.int64)
    err = 0.0
    prev_sign = 0.0
    prev_xl = 0.0
    dith = (rng.random(len(x)) + rng.random(len(x)) - 1.0) * dither_scale
    for i, v in enumerate(x):
        xl = v * 32768.0
        gain = gain_neg if xl < 0 else gain_pos
        # magnitude gating (mirrors RTL): sign-offset fades in over
        # |x| 0..16 LSB16; below that code sign is dither-dominated and
        # full comp becomes a square wave larger than the signal.
        off_eff = off * min(1.0, abs(xl) / 16.0)
        xc = xl * (1.0 + gain) - (off_eff if xl >= 0 else -off_eff)
        sign = 1.0 if xl >= 0 else -1.0
        if i > 0 and sign != prev_sign and abs(prev_xl) > 2.0:
            xc -= sign * glitch
        prev_sign = sign
        prev_xl = xl
        w = xc - err * ns_coeff
        u = w + dith[i]
        c = int(np.clip(np.floor(u), -32768, 32767))
        err = c - w
        codes[i] = c
    return codes


def analog_one(codes, dac, fs_dac, rng):
    ratio = int(round(tm.FS_ANALOG / fs_dac))
    n_an = len(codes) * ratio
    static = dac.output_fs(codes)
    zoh = np.repeat(static, ratio)
    a = np.exp(-1.0 / (tm.FS_ANALOG * P["settle_tau"]))
    settled = signal.lfilter([1 - a], [1, -a], zoh)
    area = dac.glitch_area(codes)
    ag = np.exp(-1.0 / (tm.FS_ANALOG * P["glitch_tau"]))
    imp = np.zeros(n_an)
    imp[::ratio] = area * tm.FS_ANALOG * (1 - ag)
    gl = signal.lfilter([1.0], [1, -ag], imp)
    noise_rms = 10 ** (P["noise_dbfs_rms"] / 20) * np.sqrt(
        tm.FS_ANALOG / 2 / 20000)
    noise = rng.normal(0, noise_rms, n_an)
    return settled + gl + noise


# 23-tap stage-2 half-band (rtl/oversampler2_fir.sv coefficients)
H2_P0 = np.array([-3914, 32916, -147712, 477531, -1341425, 5176900,
                  5176900, -1341425, 477531, -147712, 32916, -3914]) / 2**23


def front_os4(freq, level):
    """44.1k -> A127 2x -> stage2 2x = 176.4k, steady-state record."""
    n_in = tm.N_OUT // 2 + 1024
    t = np.arange(n_in) / tm.FS_IN
    x = 10 ** (level / 20) * np.sin(2 * np.pi * freq * t)
    up = np.zeros(2 * n_in); up[0::2] = x
    y2 = np.convolve(up, tm._H)[:2 * n_in]
    h2 = np.zeros(23); h2[0::2] = H2_P0; h2[11] = 1.0
    up4 = np.zeros(4 * n_in); up4[0::2] = y2
    y4 = np.convolve(up4, h2)
    return y4[2048:2048 + 2 * tm.N_OUT]


def run_variant(level, variant, seed):
    rng = np.random.default_rng(seed)
    dac = tm.Pcm56(rng, P)
    if variant == "os4":
        fs_dac = 176400.0
        freq = tm.coherent_freq(FREQ, 88200.0)
        x = front_os4(freq, level)
    else:
        fs_dac = 88200.0
        freq = tm.coherent_freq(FREQ, fs_dac)
        x, _ = tm.digital_front(freq, level, True, rng)
    off, gp, gn, gl = dac_coeffs(dac, fs_dac)
    kw = {}
    if variant == "baseline":
        pass
    elif variant == "off":
        kw = dict(off=off)
    elif variant == "off_half":
        kw = dict(off=off * 0.5)
    elif variant == "off_1p5":
        kw = dict(off=off * 1.5)
    elif variant == "off_wrong":
        kw = dict(off=-off)
    elif variant == "off_gain":
        kw = dict(off=off, gain_pos=gp, gain_neg=gn)
    elif variant == "glitch":
        kw = dict(glitch=gl)
    elif variant == "glitch_half":
        kw = dict(glitch=gl * 0.5)
    elif variant == "glitch_1p5":
        kw = dict(glitch=gl * 1.5)
    elif variant == "all_comp":
        kw = dict(off=off, gain_pos=gp, gain_neg=gn, glitch=gl)
    elif variant == "dither_half":
        kw = dict(dither_scale=0.5)
    elif variant == "dither_1p5":
        kw = dict(dither_scale=1.5)
    elif variant == "ns_0p75":
        kw = dict(ns_coeff=0.75)
    elif variant == "ns_0p5":
        kw = dict(ns_coeff=0.5)
    elif variant == "dc_in":
        x = x + 10 ** (-40 / 20)          # -40 dBFS source DC, no blocker
    elif variant == "dc_blocked":
        pass                              # blocker removed it exactly
    elif variant == "os4":
        pass
    else:
        raise ValueError(variant)
    codes = quantize_comp(x, rng, **kw)
    y = analog_one(codes, dac, fs_dac, rng)
    thd, thdn, _ = tm.measure(y, freq)
    return thd, thdn


VARIANTS = ["baseline", "off", "off_half", "off_1p5", "off_wrong",
            "off_gain", "glitch", "glitch_half", "glitch_1p5", "all_comp",
            "dither_half", "dither_1p5", "ns_0p75", "ns_0p5",
            "dc_in", "dc_blocked", "os4"]


def main():
    # coefficient magnitudes across seeds (what measurement must find)
    offs, gls = [], []
    for s in SEEDS:
        rng = np.random.default_rng(s)
        dac = tm.Pcm56(rng, P)
        off, gp, gn, gl = dac_coeffs(dac, 88200.0)
        offs.append(off); gls.append(gl)
    print(f"model coeff magnitudes: off(E/2) LSB16 per seed "
          f"{[round(o,2) for o in offs]}, glitch LSB16 {gls[0]:.3f}")
    print(f"{'variant':12s} " + " ".join(
        f"{lv:>15d}dBFS" for lv in LEVELS) + "   (THD / THD+N dB)")
    results = {}
    for var in VARIANTS:
        cells = []
        for lv in LEVELS:
            thds, thdns = [], []
            for s in SEEDS:
                thd, thdn = run_variant(lv, var, s)
                thds.append(10 ** (thd / 10)); thdns.append(10 ** (thdn / 10))
            t = 10 * np.log10(np.mean(thds)); n = 10 * np.log10(np.mean(thdns))
            results[(var, lv)] = (t, n)
            cells.append(f"{t:7.1f}/{n:7.1f}")
        print(f"{var:12s} " + " ".join(cells))
    print("\ndelta vs baseline (dB, negative = better):")
    for var in VARIANTS[1:]:
        cells = []
        for lv in LEVELS:
            dt = results[(var, lv)][0] - results[("baseline", lv)][0]
            dn = results[(var, lv)][1] - results[("baseline", lv)][1]
            cells.append(f"{dt:+6.1f}/{dn:+6.1f}")
        print(f"{var:12s} " + " ".join(cells))

    # slip crossfade: discontinuity energy, time domain (not THD)
    print("\nslip crossfade (1kHz -6dBFS, one-sample repeat slip):")
    fs = 44100.0
    t = np.arange(4410) / fs
    x = 0.5 * np.sin(2 * np.pi * 1000 * t)
    for log2_len in (0, 4, 5, 6):
        y = x.copy()
        slip_at = 2205
        y[slip_at:] = x[slip_at - 1:-1] if slip_at < len(x) else y[slip_at:]
        if log2_len:
            length = 1 << log2_len
            anchor, slope = y[slip_at - 1], y[slip_at - 1] - y[slip_at - 2]
            for k in range(1, length + 1):
                old = anchor + slope * k
                y[slip_at + k - 1] = old + (y[slip_at + k - 1] - old) * k / length
        # click metric: max |second difference| near slip (phase jump)
        seg = y[slip_at - 5:slip_at + 200]
        click = np.max(np.abs(np.diff(seg, 2)))
        err = np.sqrt(np.mean((y[slip_at:slip_at + 441] -
                               x[slip_at:slip_at + 441]) ** 2))
        print(f"  log2_len={log2_len}: max|d2|={click:.5f} FS, "
              f"10ms RMS error vs true={err:.5f} FS")


if __name__ == "__main__":
    main()
