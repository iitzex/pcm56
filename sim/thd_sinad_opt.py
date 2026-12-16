#!/usr/bin/env python3
"""PCM56 THD/SINAD software-optimization budget + variant sweep.

Calibrated behavioral model (your_files/pcm56-jtagg-soft-verify/thd_model.py).
SINAD = -THD+N (AES17 20 kHz LPF, harmonics+noise in band).
Ablations isolate each error source on identical DAC instances:
  digital-only : ideal DAC (no INL/glitch/settling/noise)
  analog-floor : perfect float input (no quantization) + all analog errors
  inl/glitch/settle/noise-only : that source alone, perfect digital input
Variants: NS order/coeff, dither type/amplitude, headroom, sign-offset,
per-bit INL predistortion (true / +-50% / wrong-sign coefficients),
OS4 cascade, best combo. Model, not bench measurement.
"""
import json
import sys
from pathlib import Path

import numpy as np
from scipy import signal

sys.path.insert(0, str(Path.home() / "workspace/your_files/pcm56-jtagg-soft-verify"))
import thd_model as tm  # noqa: E402
sys.path.insert(0, str(Path(__file__).resolve().parent))
from software_only_model import dac_coeffs, front_os4, H2_P0  # noqa: E402

P = dict(tm.PARAMS)
LEVELS = [0, -20, -60, -90]
FREQS = [1000.0, 6500.0, 19000.0]
SEEDS = (1, 2, 3, 4)


def quantize(x, rng, ns=(1.0,), dither="tpdf1", off=0.0, inl_err=None,
             inl_k=1.0, headroom_db=0.0):
    """Truncating quantizer mirroring rtl/audio_dsp.sv, LSB16 units.
    ns: error-feedback coeffs (w = xc - sum ns[i]*e[n-1-i]).
    inl_err: array over offset-binary codes of static error (LSB16)."""
    n = len(x)
    xl = x * 32768.0 * 10 ** (headroom_db / 20)
    if dither == "none":
        dith = np.zeros(n)
    elif dither == "rpdf":
        dith = rng.random(n) - 0.5
    elif dither.startswith("tpdf"):
        s = float(dither[4:])
        dith = (rng.random(n) + rng.random(n) - 1.0) * s
    elif dither == "hpdf":
        r = rng.random(n + 1) - 0.5
        dith = (r[1:] - r[:-1]) * 0.7071   # same variance as TPDF +-1
    else:
        raise ValueError(dither)
    codes = np.empty(n, dtype=np.int64)
    errs = [0.0] * len(ns)
    for i in range(n):
        v = xl[i]
        if off:
            v -= np.sign(v) * off * min(1.0, abs(v) / 16.0)
        if inl_err is not None:
            # magnitude gating like sign-offset: ungated, the major-carry
            # step correction is a square wave >> signal at -90 dBFS
            gate = min(1.0, abs(xl[i]) / 16.0)
            c0 = int(np.clip(np.floor(v), -32768, 32767))
            v = v - gate * inl_k * inl_err[c0 + 32768]
            c0 = int(np.clip(np.floor(v), -32768, 32767))
            v = xl[i] - gate * inl_k * inl_err[c0 + 32768]  # 2nd iteration
        w = v - sum(a * e for a, e in zip(ns, errs))
        c = int(np.clip(np.floor(w + dith[i]), -32768, 32767))
        errs = [c - w] + errs[:-1]
        codes[i] = c
    return codes


def analog(codes, dac, fs_dac, rng, inl=True, glitch=True, settle=True,
           noise=True, perfect=False, x_float=None):
    ratio = int(round(tm.FS_ANALOG / fs_dac))
    if perfect:
        static = x_float.copy()
    elif inl:
        static = dac.output_fs(codes)
    else:
        static = codes / 32768.0
    zoh = np.repeat(static, ratio)
    if settle:
        a = np.exp(-1.0 / (tm.FS_ANALOG * P["settle_tau"]))
        y = signal.lfilter([1 - a], [1, -a], zoh)
    else:
        y = zoh
    if glitch and not perfect:
        area = dac.glitch_area(codes)
        ag = np.exp(-1.0 / (tm.FS_ANALOG * P["glitch_tau"]))
        imp = np.zeros(len(zoh))
        imp[::ratio] = area * tm.FS_ANALOG * (1 - ag)
        y = y + signal.lfilter([1.0], [1, -ag], imp)
    if noise:
        nr = 10 ** (P["noise_dbfs_rms"] / 20) * np.sqrt(tm.FS_ANALOG / 2 / 20000)
        y = y + rng.normal(0, nr, len(zoh))
    return y


def run(freq_t, level, variant, seed):
    rng = np.random.default_rng(seed)
    dac = tm.Pcm56(rng, P)
    os4 = variant in ("os4", "combo_os4", "combo2_os4")
    fs_dac = 176400.0 if os4 else 88200.0
    freq = tm.coherent_freq(freq_t, 88200.0)
    x = front_os4(freq, level) if os4 else tm.digital_front(freq, level, True, rng)[0]
    off, gp, gn, gl = dac_coeffs(dac, fs_dac)
    inl_err = (dac.output_fs(np.arange(-32768, 32768)) * 32768
               - np.arange(-32768, 32768))
    kw, ak = {}, {}
    if variant == "baseline":
        pass
    elif variant == "digital_only":
        ak = dict(inl=False, glitch=False, settle=False, noise=False)
    elif variant == "analog_floor":
        return tm.measure(analog(None, dac, fs_dac, rng, perfect=True,
                                 x_float=x), freq)[:2]
    elif variant in ("inl_only", "glitch_only", "settle_only", "noise_only"):
        # perfect digital input, single analog source: emulate via codes
        # from float x at 24-bit precision then toggle sources
        codes24 = np.clip(np.round(x * 32768), -32768, 32767).astype(np.int64)
        ak = dict(inl=variant == "inl_only", glitch=variant == "glitch_only",
                  settle=variant == "settle_only", noise=variant == "noise_only")
        return tm.measure(analog(codes24, dac, fs_dac, rng, **ak), freq)[:2]
    elif variant == "ns0":
        kw = dict(ns=(0.0,))
    elif variant == "ns0p5":
        kw = dict(ns=(0.5,))
    elif variant == "ns0p75":
        kw = dict(ns=(0.75,))
    elif variant == "ns2":
        kw = dict(ns=(2.0, -1.0))
    elif variant == "ns2_damped":
        kw = dict(ns=(1.5, -0.5))
    elif variant == "ns2_soft":
        kw = dict(ns=(1.2, -0.3))
    elif variant in ("dith_none", "dith_rpdf", "dith_tpdf0.5",
                     "dith_tpdf1.5", "dith_hpdf"):
        kw = dict(dither=variant[5:])
    elif variant.startswith("hr"):
        kw = dict(headroom_db=float(variant[2:]))
    elif variant == "off":
        kw = dict(off=off)
    elif variant == "perbit":
        kw = dict(inl_err=inl_err, inl_k=1.0)
    elif variant == "perbit_half":
        kw = dict(inl_err=inl_err, inl_k=0.5)
    elif variant == "perbit_1p5":
        kw = dict(inl_err=inl_err, inl_k=1.5)
    elif variant == "perbit_wrong":
        kw = dict(inl_err=inl_err, inl_k=-1.0)
    elif variant == "os4":
        pass
    elif variant == "combo":
        kw = dict(inl_err=inl_err, ns=(1.5, -0.5))
    elif variant == "combo_os4":
        kw = dict(inl_err=inl_err, ns=(1.5, -0.5))
    elif variant == "ns2soft_hpdf":
        kw = dict(ns=(1.2, -0.3), dither="hpdf")
    elif variant == "combo2":
        kw = dict(inl_err=inl_err, ns=(1.2, -0.3), dither="hpdf")
    elif variant == "combo2_os4":
        kw = dict(inl_err=inl_err, ns=(1.2, -0.3), dither="hpdf")
    else:
        raise ValueError(variant)
    codes = quantize(x, rng, **kw)
    return tm.measure(analog(codes, dac, fs_dac, rng, **ak), freq)[:2]


def avg(freq, level, variant):
    r = [run(freq, level, variant, s) for s in SEEDS]
    thd = np.mean([10 ** (a / 10) for a, _ in r])
    thdn = np.mean([10 ** (b / 10) for _, b in r])
    return 10 * np.log10(thd), 10 * np.log10(thdn)


def table(title, variants, freqs):
    print(f"\n== {title} (THD/SINAD dB, SINAD=-THD+N) ==")
    out = {}
    for f in freqs:
        print(f"-- {f:.0f} Hz --")
        print(f"{'variant':16s} " + " ".join(f"{lv:>14d}dBFS" for lv in LEVELS))
        for v in variants:
            cells = []
            for lv in LEVELS:
                t, n = avg(f, lv, v)
                out[f"{v}@{f:.0f}/{lv}"] = [round(t, 2), round(-n, 2)]
                cells.append(f"{t:6.1f}/{-n:6.1f}")
            print(f"{v:16s} " + " ".join(cells))
    return out


def idle_tone():
    """-110 dBFS sine + DC: max in-band spur rel FS, NS/dither variants."""
    print("\n== idle tone (-110 dBFS 1kHz, digital-only, max spur dBFS) ==")
    rng = np.random.default_rng(7)
    freq = tm.coherent_freq(1000.0, 88200.0)
    x, _ = tm.digital_front(freq, -110, True, rng)
    for name, kw in [("ns1 tpdf1", {}), ("ns2", dict(ns=(2.0, -1.0))),
                     ("ns2_damped", dict(ns=(1.5, -0.5))),
                     ("no dither", dict(dither="none")),
                     ("rpdf", dict(dither="rpdf")),
                     ("hpdf", dict(dither="hpdf")),
                     ("ns2soft+hpdf", dict(ns=(1.2, -0.3), dither="hpdf"))]:
        codes = quantize(x, np.random.default_rng(7), **kw)
        spec = np.abs(np.fft.rfft(codes / 32768 * np.hanning(len(codes)))) ** 2
        k1 = int(round(freq / 88200 * len(codes)))
        band = spec[4:int(20000 / 88200 * len(codes))].copy()
        band[max(0, k1 - 6):k1 + 6] = 0
        spur = 10 * np.log10(band.max() / (len(codes) / 4) ** 2)
        print(f"  {name:12s} max spur {spur:7.1f} dBFS")


def main():
    results = {}
    results.update(table("SINAD budget ablation",
                         ["baseline", "digital_only", "analog_floor",
                          "inl_only", "glitch_only", "settle_only",
                          "noise_only"], FREQS))
    # jitter analytic bound
    print("\njitter SINAD bound -20log10(2*pi*f*tj):")
    for tj in (10e-12, 100e-12, 1e-9):
        print(f"  tj={tj*1e12:6.0f}ps: " + " ".join(
            f"{f:.0f}Hz {-20*np.log10(2*np.pi*f*tj):6.1f}dB" for f in FREQS))
    results.update(table("NS / dither variants (1kHz)",
                         ["baseline", "ns0", "ns0p5", "ns0p75", "ns2",
                          "ns2_damped", "ns2_soft", "dith_none", "dith_rpdf",
                          "dith_tpdf0.5", "dith_tpdf1.5", "dith_hpdf"],
                         [1000.0]))
    results.update(table("headroom / compensation / OS4 / combo",
                         ["baseline", "hr-0.5", "hr-1", "hr-2", "hr-3",
                          "off", "perbit", "perbit_half", "perbit_1p5",
                          "perbit_wrong", "os4", "combo", "combo_os4",
                          "ns2soft_hpdf", "combo2", "combo2_os4"],
                         [1000.0, 6500.0]))
    idle_tone()
    # FIR peak overshoot (headroom need)
    rng = np.random.default_rng(1)
    x, _ = tm.digital_front(tm.coherent_freq(1000, 88200), 0, True, rng)
    print(f"\nA127 0dBFS sine peak: {20*np.log10(np.abs(x).max()):+.3f} dBFS")
    out = Path("build/thd_sinad_opt.json")
    out.parent.mkdir(exist_ok=True)
    out.write_text(json.dumps(results, indent=1))
    print(f"wrote {out}")


if __name__ == "__main__":
    main()
