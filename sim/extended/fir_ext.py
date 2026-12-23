#!/usr/bin/env python3
"""FIR extended: 250k frames RTL vs exact integer golden (1M samples),
INVERSE_SINC 50k, extremes, random tone image sweep (200 tones, model).
Outputs to build/extended/. Requires numpy."""
import json, math, os, subprocess, sys
from pathlib import Path
import numpy as np

ROOT = Path(__file__).resolve().parents[2]
EXT = ROOT / "build/extended"
T = Path(os.environ.get("FPGA_APT", Path.home() / "workspace/tools/fpga-apt/usr"))
sys.path.insert(0, str(ROOT / "sim"))
from gen_fir_vectors import parse_coeffs, parse_precomp, MAX24, MIN24  # noqa

def expected(x, p0, pre=None):
    if pre is not None:
        # 15-tap inverse-sinc pre-compensator ahead of the half-band.
        zacc = np.convolve(x.astype(np.int64),
                           np.array(pre, dtype=np.int64))[:len(x)]
        x = np.clip(zacc >> 23, MIN24, MAX24)
    c = np.array(p0, dtype=np.int64)
    acc = np.convolve(x.astype(np.int64), c)[:len(x)]
    p0out = np.clip(acc >> 23, MIN24, MAX24)
    p1out = np.zeros_like(x)
    p1out[31:] = x[:-31]
    sat = int(np.sum((acc >> 23) > MAX24) + np.sum((acc >> 23) < MIN24))
    return p0out, p1out, sat

def gen_stimulus(n=250000, seed=20261216):
    rng = np.random.default_rng(seed)
    x = np.zeros((n, 2), dtype=np.int64)
    seg = n // 10
    x[0:seg] = rng.integers(MIN24, MAX24+1, size=(seg, 2))            # uniform
    x[seg:2*seg] = np.clip(rng.normal(0, MAX24/4, size=(seg, 2)),
                           MIN24, MAX24)                               # gaussian
    alpha = np.array([MAX24, MIN24, 0, 1, -1, MAX24//2, MIN24//2, 255, -256])
    x[2*seg:3*seg] = alpha[rng.integers(0, len(alpha), size=(seg, 2))]  # extremes
    for s in range(3*seg, 4*seg, 1000):                                # sine+noise
        m = min(1000, 4*seg - s); t = np.arange(m)
        for ch in range(2):
            f = rng.uniform(0.001, 0.45); ph = rng.uniform(0, 6.28)
            amp = rng.uniform(0.1, 1.0) * MAX24
            x[s:s+m, ch] = np.clip(amp*np.sin(2*np.pi*f*t+ph)
                                   + rng.normal(0, MAX24/100, m), MIN24, MAX24)
    for s in range(4*seg, 5*seg, 500):                                 # DC steps
        x[s:s+500] = rng.integers(MIN24, MAX24+1, size=2)
    for s in range(5*seg, 6*seg, 250):                                 # Nyquist
        amp = rng.integers(0, MAX24, size=2)
        sign = np.where(np.arange(250) % 2 == 0, 1, -1)[:, None]
        x[s:s+250] = sign * amp
    s = 6*seg                                                          # square
    while s < 7*seg:
        period = int(rng.integers(2, 200)); m = min(period*10, 7*seg-s)
        t = np.arange(m)
        for ch in range(2):
            amp = rng.integers(MAX24//4, MAX24)
            x[s:s+m, ch] = np.where((t % period) < period//2, amp, -amp)
        s += m
    x[7*seg:8*seg] = 0                                                # silence+impulse
    idx = rng.integers(7*seg, 8*seg, size=200)
    x[idx] = rng.integers(MIN24, MAX24+1, size=(200, 2))
    p0, _ = parse_coeffs()                                             # sat-directed
    s = 8*seg
    while s + 64 <= 9*seg:
        pat = np.array([MAX24 if c >= 0 else MIN24 for c in reversed(p0)])
        if rng.random() < 0.5:
            pat = np.clip(-pat, MIN24, MAX24)
        x[s:s+64, 0] = pat
        x[s:s+64, 1] = np.clip(-pat, MIN24, MAX24)
        s += 64
    x[9*seg:] = rng.integers(-512, 513, size=(n-9*seg, 2))             # LSB level
    return x

def write_hex(path, x):
    with open(path, "w") as f:
        f.write(f"{len(x):06x}\n")
        for l, r in x:
            f.write(f"{int(l) & 0xFFFFFF:06x}\n{int(r) & 0xFFFFFF:06x}\n")

def run_rtl(x, name, inverse_sinc=False):
    EXT.mkdir(parents=True, exist_ok=True)
    (EXT / "bin").mkdir(exist_ok=True)
    stim = EXT / f"{name}_stim.hex"; out = EXT / f"{name}_out.txt"
    write_hex(stim, x)
    vvp = EXT / "bin" / ("fir_ext_is.vvp" if inverse_sinc else "fir_ext.vvp")
    if not vvp.exists():
        cmd = [str(T/"bin/iverilog"), f"-B{T}/lib/x86_64-linux-gnu/ivl",
               "-g2012", "-o", str(vvp)]
        if inverse_sinc:
            cmd.append("-DEXT_IS")
        cmd += [str(ROOT/"rtl/oversampler_fir.sv"),
                str(ROOT/"sim/extended/fir_ext_tb.sv")]
        subprocess.run(cmd, check=True)
    p = subprocess.run([str(T/"bin/vvp"), str(vvp), f"+stim={stim}",
                        f"+out={out}"], capture_output=True, text=True,
                       timeout=1800)
    print(p.stdout.strip())
    if p.returncode != 0:
        raise RuntimeError(f"RTL run {name} failed: {p.stderr[-500:]}")
    return np.loadtxt(out, dtype=np.int64).reshape(-1, 4)

def check(x, rtl_out, inverse_sinc=False, label=""):
    p0, _ = parse_coeffs()
    pre = parse_precomp(os4=False) if inverse_sinc else None
    res = {}; total_mism = 0; total_sat = 0
    for ch in range(2):
        e0, e1, sat = expected(x[:, ch], p0, pre)
        total_sat += sat
        m0 = int(np.sum(rtl_out[:, ch] != e0))
        m1 = int(np.sum(rtl_out[:, 2+ch] != e1))
        total_mism += m0 + m1
        res[f"ch{ch}"] = dict(phase0_mism=m0, phase1_mism=m1, sat_events=sat,
                              max_abs_out=int(np.max(np.abs(rtl_out[:, [ch, 2+ch]]))))
    res.update(label=label, frames=len(x), samples=len(x)*4,
               mismatches=total_mism, sat_events=total_sat,
               ok=total_mism == 0)
    print(json.dumps(res))
    return res

def tone_image_model(n_tones=200, seed=777):
    rng = np.random.default_rng(seed)
    p0, _ = parse_coeffs()
    N = 8192; worst = []
    for i in range(n_tones):
        k = int(rng.integers(10, 1850)) * 2      # even: coherent in segment
        amp_db = rng.uniform(-60, 0)
        amp = MAX24 * 10**(amp_db/20); ph = rng.uniform(0, 2*np.pi)
        t = np.arange(N)
        x = np.round(amp * np.sin(2*np.pi*k*t/N + ph)).astype(np.int64)
        e0, e1, _ = expected(x, p0)
        y = np.empty(2*N); y[0::2] = e0; y[1::2] = e1
        seg = y[N:]
        spec = np.fft.rfft(seg)
        def mag_at(freq_norm):
            b = freq_norm * len(seg) / 2
            lo = max(0, int(math.floor(b))-2); hi = min(len(spec), lo+5)
            return np.max(np.abs(spec[lo:hi]))
        tone = mag_at(k/N); image = mag_at(1 - k/N)
        worst.append((20*math.log10(image/tone + 1e-300), k/N*44100, amp_db))
    worst.sort(reverse=True)
    return worst

def main():
    results = {}
    x = gen_stimulus()
    results["random_250k"] = check(x, run_rtl(x, "fir_ext"),
                                   label="A127 flat, 250k frames mixed dist")
    xis = x[:50000]
    results["inverse_sinc_50k"] = check(
        xis, run_rtl(xis, "fir_ext_is", inverse_sinc=True),
        inverse_sinc=True, label="INVERSE_SINC 50k frames")
    ext_segs = [(MAX24, MIN24)]*200 + [(MIN24, MAX24)]*200 + [(0, 0)]*200
    ext_segs += [(MAX24 if i % 2 == 0 else MIN24,
                  MIN24 if i % 2 == 0 else MAX24) for i in range(400)]
    ext_segs += [(MAX24, MAX24)]*50 + [(MIN24, MIN24)]*50
    ext_segs += [(1, -1)]*200 + [(-1, 1)]*200
    xe = np.array(ext_segs, dtype=np.int64)
    rtl_e = run_rtl(xe, "fir_extremes")
    results["extremes"] = check(xe, rtl_e, label="extremes directed")
    results["extremes"]["dc_full_phase0"] = int(rtl_e[199, 0])
    results["extremes"]["silence_phase0"] = int(rtl_e[599, 0])
    results["extremes"]["nyquist_max_abs"] = int(np.max(np.abs(rtl_e[600:1000])))
    worst = tone_image_model()
    results["tone_model"] = dict(
        n=200, worst_image_dbc=round(worst[0][0], 1),
        worst_freq_hz=round(worst[0][1]), worst_amp_db=round(worst[0][2], 1),
        median_image_dbc=round(float(np.median([w[0] for w in worst])), 1))
    print("tone model worst:", worst[:3])
    EXT.mkdir(parents=True, exist_ok=True)
    (EXT/"fir_results.json").write_text(json.dumps(results, indent=1))
    ok = all(v.get("ok", True) for v in results.values() if isinstance(v, dict))
    print("FIR-EXT", "PASS" if ok else "FAIL")
    return 0 if ok else 1

if __name__ == "__main__":
    sys.exit(main())
