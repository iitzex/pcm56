#!/usr/bin/env python3
"""Constrained-random test + functional coverage for pcm56.

每 config x seed: 產生 constrained-random stimulus -> iverilog stage probe
-> 每階段餵 RTL 上一階段 dump 給軟體模型 (同目錄 stages.py),
輸出 exact 比對 (mismatch 0 才 PASS) -> 從 dump 統計功能涵蓋 bins。

Usage: python3 random_test.py [--seeds N] [--seed0 S] [--only CFG]
結果寫 results.json (同目錄)。
"""
import argparse
import json
import math
import random
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
sys.path.insert(0, str(HERE))
from stages import (Compensation, DcBlock, HalfBand127, HalfBand23,  # noqa: E402
                    Precomp, Quantizer, SlipXfade)

RTL_SRC = [f"rtl/{n}.sv" for n in (
    "i2s_top i2s_receiver audio_dsp pcm56_transmitter oversampler_fir "
    "oversampler2_fir async_fifo reset_sync input_sync timing_gen "
    "calib_regs dc_block slip_xfade").split()]

MAX24, MIN24 = (1 << 23) - 1, -(1 << 23)
COMP_KW = dict(comp_en=True, glitch_en=True, off_l=300, off_r=-200,
               glitch_l=150, glitch_r=-100)

# name: defs, os factor (1=NOS,2,4), isinc, headroom, dc, comp, vvp args
CONFIGS = {
    "os2":            dict(defs=[], osf=2, isinc=False, hr=True, dc=False, comp=False),
    "os2_is_hr":      dict(defs=["BT_IS"], osf=2, isinc=True, hr=True, dc=False, comp=False),
    "os2_is_nohr":    dict(defs=["BT_IS", "BT_NO_HR"], osf=2, isinc=True, hr=False, dc=False, comp=False),
    "os4":            dict(defs=["OS4"], osf=4, isinc=False, hr=True, dc=False, comp=False),
    "os4_is_hr":      dict(defs=["OS4", "BT_IS"], osf=4, isinc=True, hr=True, dc=False, comp=False),
    "os4_is_nohr":    dict(defs=["OS4", "BT_IS", "BT_NO_HR"], osf=4, isinc=True, hr=False, dc=False, comp=False),
    "nos":            dict(defs=["BT_NOS"], osf=1, isinc=False, hr=True, dc=False, comp=False),
    "nos_dc_comp":    dict(defs=["BT_NOS", "BT_DC", "BT_COMP"], osf=1, isinc=False, hr=True, dc=True, comp=True),
    "os2_is_dc_comp": dict(defs=["BT_IS", "BT_DC", "BT_COMP"], osf=2, isinc=True, hr=True, dc=True, comp=True),
    "os4_dc_comp":    dict(defs=["OS4", "BT_DC", "BT_COMP"], osf=4, isinc=False, hr=True, dc=True, comp=True),
    "os2_drift_slow": dict(defs=["BT_IS"], osf=2, isinc=True, hr=True, dc=False, comp=False,
                           vvp=["+bck_half=88"], drift="slow"),
    "os2_drift_fast": dict(defs=[], osf=2, isinc=False, hr=True, dc=False, comp=False,
                           vvp=["+bck_half=72"], drift="fast"),
    "os2_drift_fast_sf": dict(defs=["BT_PREFILL"], osf=2, isinc=False, hr=True,
                              dc=False, comp=False, vvp=["+bck_half=64"],
                              drift="fast", seq=True),
    "os2_lj":         dict(defs=["BT_LJ", "BT_IS"], osf=2, isinc=True, hr=True, dc=False, comp=False),
    "os2_128fs":      dict(defs=["BT_IS", "BT_MCK_DIV2"], osf=2, isinc=True, hr=True, dc=False,
                           comp=False, vvp=["+mck_half=40"]),
    "os2_512fs":      dict(defs=["BT_MCK_DIV8"], osf=2, isinc=False, hr=True, dc=False,
                           comp=False, vvp=["+mck_half=10"]),
}

# 功能涵蓋 bins: name -> 說明 (全部必須 hit 才 100%)
COVERPOINTS = {
    "mode_os2": "OS2 模式執行", "mode_os4": "OS4 模式執行", "mode_nos": "NOS 模式執行",
    "is_on": "inverse-sinc 開", "is_off": "inverse-sinc 關",
    "hr_on": "headroom -0.75dB 開", "hr_off": "headroom 關 (unity clip)",
    "dc_on": "dc_block 開", "dc_off": "dc_block 關",
    "comp_on": "compensation+glitch 開", "comp_off": "compensation 關",
    "comp_gain": "compensation gain 非零 (dsp_unit)",
    "lj_format": "Left-Justified 輸入", "i2s_format": "I2S 輸入",
    "mck_128fs": "128Fs", "mck_256fs": "256Fs", "mck_512fs": "512Fs",
    "slip_event": "slip 事件發生", "xfade_fade": "slip_xfade 真 fade (輸出 != 輸入)",
    "fifo_repeat": "FIFO repeat (slow drift)", "fifo_drop": "FIFO drop (fast drift)",
    "in_zero": "輸入全零", "in_full_pos": "輸入滿幅正", "in_full_neg": "輸入滿幅負",
    "in_lsb": "輸入 LSB 級", "in_dc_offset": "輸入 DC offset",
    "in_alt_full": "輸入滿幅交替 (飽和壓力)",
    "sign_pp": "L+/R+", "sign_pn": "L+/R-", "sign_np": "L-/R+", "sign_nn": "L-/R-",
    "zero_cross": "零交越 (glitch 觸發條件)",
    "dsp_sat_pos": "DSP 輸出正飽和 32767", "dsp_sat_neg": "DSP 輸出負飽和 -32768",
    "precomp_clip": "precomp z 達滿幅 (clip 邊界)",
    "dc_est_nonzero": "dc estimator 非零",
    "quant_err_nonzero": "quantizer error feedback 非零",
    "tx_frames": "serial TX 有輸出 frame",
}


def clamp24(v):
    return max(MIN24, min(MAX24, int(v)))


def gen_stimulus(seed, frames=900):
    rng = random.Random(seed)
    out = [(0, 0)] * 40
    # directed corners (每 seed 都含, 保證 corner bins 可達)
    out += [(MAX24, MAX24)] * 24 + [(MIN24, MIN24)] * 24
    out += [(MAX24, MIN24), (MIN24, MAX24)] * 16          # alt full
    out += [(1, -1), (-1, 1), (255, -255), (-256, 256), (0, 0)] * 6
    dc_l, dc_r = rng.randint(-2**21, 2**21), rng.randint(-2**21, 2**21)
    out += [(clamp24(dc_l + rng.randint(-1000, 1000)),
             clamp24(dc_r + rng.randint(-1000, 1000))) for _ in range(60)]
    # constrained-random segments
    while len(out) < frames:
        kind = rng.choice(["rand_full", "rand_small", "sine", "step",
                           "noise_dc", "burst_zero", "alt"])
        n = rng.randint(40, 140)
        if kind == "rand_full":
            out += [(rng.randint(MIN24, MAX24), rng.randint(MIN24, MAX24))
                    for _ in range(n)]
        elif kind == "rand_small":
            a = rng.choice([10, 1000, 100000])
            out += [(rng.randint(-a, a), rng.randint(-a, a)) for _ in range(n)]
        elif kind == "sine":
            fl, fr = rng.uniform(0.001, 0.45), rng.uniform(0.001, 0.45)
            al = rng.uniform(0.1, 1.0) * MAX24
            ar = rng.uniform(0.1, 1.0) * MAX24
            pl, pr = rng.uniform(0, 6.28), rng.uniform(0, 6.28)
            off = rng.randint(-2**20, 2**20)
            out += [(clamp24(off + al * math.sin(2 * math.pi * fl * i + pl)),
                     clamp24(off + ar * math.sin(2 * math.pi * fr * i + pr)))
                    for i in range(n)]
        elif kind == "step":
            v = (rng.randint(MIN24, MAX24), rng.randint(MIN24, MAX24))
            out += [v] * n
        elif kind == "noise_dc":
            dl, dr = rng.randint(-2**22, 2**22), rng.randint(-2**22, 2**22)
            out += [(clamp24(dl + rng.randint(-2**18, 2**18)),
                     clamp24(dr + rng.randint(-2**18, 2**18)))
                    for _ in range(n)]
        elif kind == "burst_zero":
            out += [(0, 0)] * n
        else:  # alt
            a, b = rng.randint(2**22, MAX24), rng.randint(2**22, MAX24)
            out += [(a, -b), (-a, b)] * (n // 2)
    out += [(0, 0)] * 80
    return out


def write_stimulus(dump, frames):
    with (dump / "stimulus.hex").open("w") as f:
        f.write(f"{len(frames):06x}\n")
        for l, r in frames:
            f.write(f"{l & 0xFFFFFF:06x}\n{r & 0xFFFFFF:06x}\n")
        for _ in range(max(0, 32768 * 2 - len(frames) * 2)):
            f.write("000000\n")
    with (dump / "stimulus.csv").open("w") as f:
        f.write("idx left right\n")
        for i, (l, r) in enumerate(frames):
            f.write(f"{i} {l} {r}\n")


def load(dump, name, skip_header=False):
    rows = []
    for line in (dump / name).read_text().splitlines():
        if skip_header:
            skip_header = False
            continue
        if line.strip():
            rows.append([int(v) for v in line.split()])
    return rows


def compare(expected, actual, lag_range=range(-4, 401)):
    best = None
    for lag in lag_range:
        pairs = [(expected[i - lag], actual[i])
                 for i in range(len(actual)) if 0 <= i - lag < len(expected)]
        if len(pairs) < 50:
            continue
        mism = sum(1 for e, a in pairs if e != a)
        score = (mism, abs(lag))
        if best is None or score < best[0]:
            best = (score, lag, len(pairs), mism)
    if best is None:
        return dict(compared=0, lag=None, mismatches=-1)
    return dict(compared=best[2], lag=best[1], mismatches=best[3])


def run_one(name, cfg, seed, cov):
    dump = HERE / "runs" / f"{name}_s{seed}"
    dump.mkdir(parents=True, exist_ok=True)
    frames = ([(0, 0)] * 40 + [(i * 4096 - 2**22, -(i * 4096 - 2**22)) for i in range(1100)]
              if cfg.get("seq") else
              gen_stimulus(seed * 100003 + hash(name) % 10007))
    write_stimulus(dump, frames)
    defs = ["ENABLE_FIFO=1"] + (["ENABLE_OS=1"] if cfg["osf"] >= 2 else []) + cfg["defs"]
    vvp = dump / "tb.vvp"
    if not (HERE / "runs" / f"{name}.vvp").exists():
        cmd = (["iverilog", "-g2012"] + [f"-D{d}" for d in defs] +
               ["-o", str(HERE / "runs" / f"{name}.vvp")] +
               [str(REPO / s) for s in RTL_SRC] + [str(HERE / "stage_probe_tb.sv")])
        subprocess.run(cmd, check=True, capture_output=True)
    subprocess.run(["vvp", str(HERE / "runs" / f"{name}.vvp"),
                    f"+outdir={dump}"] + cfg.get("vvp", []),
                   check=True, capture_output=True)

    stim = frames
    rx = [(r[1], r[2]) for r in load(dump, "rx.txt")]
    cond = load(dump, "cond.txt")
    fifo_out = [(r[1], r[2]) for r in cond]
    dc_out = [(r[3], r[4]) for r in cond]
    cond_out = [(r[12], r[13]) for r in cond]
    trig = load(dump, "trig.txt")
    trig_in = [(r[1], r[2]) for r in trig]
    z_out = [(r[3], r[4]) for r in trig]
    dsp = load(dump, "dsp_in.txt")
    dsp_in = [(r[3], r[4]) for r in dsp]
    xc = [(r[17], r[18]) for r in dsp]
    dsp_out = [(r[1], r[2]) for r in load(dump, "dsp_out.txt")]
    tx = [(r[1], r[2]) for r in load(dump, "tx.txt")]

    R = {}
    R["rx"] = compare(stim, rx)
    if cfg.get("drift") == "slow":
        # fifo_out = rx with repeats only: subsequence check
        i, repeats, bad = 0, 0, 0
        prev = None
        for fr in fifo_out:
            if prev is not None and fr == prev and (i >= len(rx) or rx[i] != fr):
                repeats += 1
                continue
            while i < len(rx) and rx[i] != fr:
                i += 1
            if i >= len(rx):
                bad += 1
            else:
                i += 1
            prev = fr
        R["fifo"] = dict(compared=len(fifo_out), lag=0, mismatches=bad)
        if repeats > 0:
            cov.add("fifo_repeat")
    elif cfg.get("drift") == "fast":
        # fifo_out must be rx with only repeats (slip) and drops
        # (recenter): exact DP alignment over (fifo_idx, rx_idx).
        from collections import deque
        seen = {(0, 0)}
        q = deque([(0, 0)])
        aligned_at = None
        while q:
            fi, ri = q.popleft()
            if fi >= len(fifo_out):
                aligned_at = ri
                break
            if fi > 0 and fifo_out[fi] == fifo_out[fi - 1] and \
                    (fi + 1, ri) not in seen:
                seen.add((fi + 1, ri)); q.append((fi + 1, ri))
            if ri < len(rx) and (fi, ri + 1) not in seen:
                seen.add((fi, ri + 1)); q.append((fi, ri + 1))
            if ri < len(rx) and fifo_out[fi] == rx[ri] and \
                    (fi + 1, ri + 1) not in seen:
                seen.add((fi + 1, ri + 1)); q.append((fi + 1, ri + 1))
        R["fifo"] = dict(compared=len(fifo_out), lag=0,
                         mismatches=0 if aligned_at is not None else 1)
        # drop evidence: with unique seq stimulus, rx indices skipped
        # before the last consumed index are true drops.
        if cfg.get("seq"):
            idx = {f: i for i, f in enumerate(rx)}
            consumed = sorted({idx[f] for f in fifo_out if f in idx})
            if consumed and consumed[-1] + 1 - len(consumed) > 0:
                cov.add("fifo_drop")
        if any(fifo_out[i] == fifo_out[i - 1]
               for i in range(1, len(fifo_out))):
            cov.add("fifo_repeat")
    else:
        R["fifo"] = compare(rx, fifo_out)

    dc = DcBlock(en=bool(cond[0][5]), shift=cond[0][6])
    dc.dc_l, dc.dc_r = cond[0][7], cond[0][8]
    R["dc_block"] = compare([dc.push(l, r) for l, r in fifo_out], dc_out, range(0, 1))

    xf = SlipXfade()
    exp = [xf.push(r[3], r[4], slip=bool(r[9]), en=bool(r[10]),
                   log2_len=r[11]) for r in cond]
    R["slip_xfade"] = compare(exp, cond_out, range(0, 1))
    if any(r[9] for r in cond):
        cov.add("slip_event")
    if any(e != (r[3], r[4]) for e, r in zip(exp, cond)):
        cov.add("xfade_fade")

    if cfg["osf"] == 1:
        R["fir_bypass"] = compare(cond_out, dsp_in)
    else:
        R["cond_trig"] = compare(cond_out, trig_in)
        if cfg["isinc"]:
            pre = Precomp(os4=cfg["osf"] == 4, en=True, headroom=cfg["hr"])
            R["precomp"] = compare([pre.push(l, r) for l, r in trig_in], z_out)
            fir_src = z_out
            if any(abs(v) >= MAX24 - 1 for pair in z_out for v in pair):
                cov.add("precomp_clip")
        else:
            fir_src = trig_in
        fir1 = HalfBand127()
        exp1 = []
        for l, r in fir_src:
            ph0, ph1 = fir1.push(l, r)
            exp1 += [ph0, ph1]
        if cfg["osf"] == 4:
            fir1_act = [(r[2], r[3]) for r in load(dump, "fir1.txt")]
            R["halfband127"] = compare(exp1, fir1_act)
            fir2 = HalfBand23()
            exp2 = []
            for l, r in fir1_act:
                a0l, a0r, a1l, a1r = fir2.push(l, r)
                exp2 += [(a0l, a0r), (a1l, a1r)]
            R["halfband23"] = compare(exp2, dsp_in)
        else:
            R["halfband127"] = compare(exp1, dsp_in)

    comp = Compensation(**COMP_KW) if cfg["comp"] else Compensation()
    R["compensation"] = compare([comp.push(l, r) for l, r in dsp_in], xc, range(0, 1))

    q = Quantizer()
    first = dsp[0]
    q.set_lfsr_state(first[9], first[10], first[11], first[12])
    q.err_l, q.err_r = first[7], first[8]
    q.err2_l, q.err2_r = first[13], first[14]
    q.prev_rpdf_l, q.prev_rpdf_r = first[15], first[16]
    exp_out, prev_cycle = [], first[1]
    for row in dsp:
        q.advance(row[1] - prev_cycle)
        prev_cycle = row[1]
        exp_out.append(q.push(row[17], row[18]))
    R["quantizer"] = compare(exp_out, dsp_out, range(0, 1))
    R["tx"] = compare(dsp_out, tx)

    # ---- coverage bins from actual data ----
    cov.add({1: "mode_nos", 2: "mode_os2", 4: "mode_os4"}[cfg["osf"]])
    cov.add("is_on" if cfg["isinc"] else "is_off")
    if cfg["isinc"]:
        cov.add("hr_on" if cfg["hr"] else "hr_off")
    cov.add("dc_on" if cfg["dc"] else "dc_off")
    cov.add("comp_on" if cfg["comp"] else "comp_off")
    cov.add("lj_format" if "BT_LJ" in cfg["defs"] else "i2s_format")
    if "BT_MCK_DIV2" in cfg["defs"]:
        cov.add("mck_128fs")
    elif "BT_MCK_DIV8" in cfg["defs"]:
        cov.add("mck_512fs")
    else:
        cov.add("mck_256fs")
    for l, r in stim:
        if l == 0 and r == 0:
            cov.add("in_zero")
        if l >= MAX24 - 1 or r >= MAX24 - 1:
            cov.add("in_full_pos")
        if l <= MIN24 + 1 or r <= MIN24 + 1:
            cov.add("in_full_neg")
        if 0 < abs(l) <= 256 or 0 < abs(r) <= 256:
            cov.add("in_lsb")
        if l > 0 and r > 0:
            cov.add("sign_pp")
        if l > 0 and r < 0:
            cov.add("sign_pn")
        if l < 0 and r > 0:
            cov.add("sign_np")
        if l < 0 and r < 0:
            cov.add("sign_nn")
    if any(abs(l) > 2**20 and abs(r) > 2**20 for l, r in stim):
        cov.add("in_dc_offset")
    if any(stim[i] == (MAX24, MIN24) and stim[i + 1] == (MIN24, MAX24)
           for i in range(len(stim) - 1)):
        cov.add("in_alt_full")
    if any((dsp_in[i][0] > 0) != (dsp_in[i + 1][0] > 0) or
           (dsp_in[i][1] > 0) != (dsp_in[i + 1][1] > 0)
           for i in range(len(dsp_in) - 1)):
        cov.add("zero_cross")
    if any(v >= 32767 for p in dsp_out for v in p):
        cov.add("dsp_sat_pos")
    if any(v <= -32768 for p in dsp_out for v in p):
        cov.add("dsp_sat_neg")
    if any(r[7] != 0 or r[8] != 0 for r in cond):
        cov.add("dc_est_nonzero")
    if any(r[7] != 0 or r[8] != 0 for r in dsp):
        cov.add("quant_err_nonzero")
    if tx:
        cov.add("tx_frames")
    return R


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seeds", type=int, default=4)
    ap.add_argument("--seed0", type=int, default=1)
    ap.add_argument("--only", default=None)
    ap.add_argument("--jobs", type=int, default=1)
    args = ap.parse_args()

    cov = set()
    results = {}
    total_compared = total_mism = 0
    cfgs = {k: v for k, v in CONFIGS.items()
            if not args.only or k == args.only}
    tasks = [(n, c, s) for n, c in cfgs.items()
             for s in range(args.seed0, args.seed0 + args.seeds)]
    if args.jobs > 1:
        # pre-build TBs serially, then parallel runs (cov merged via files)
        import concurrent.futures as cf
        (HERE / "runs").mkdir(exist_ok=True)
        for n, c in cfgs.items():  # pre-build TBs serially
            if not (HERE / "runs" / f"{n}.vvp").exists():
                defs = ["ENABLE_FIFO=1"] + (["ENABLE_OS=1"] if c["osf"] >= 2 else []) + c["defs"]
                subprocess.run(["iverilog", "-g2012"] + [f"-D{d}" for d in defs] +
                               ["-o", str(HERE / "runs" / f"{n}.vvp")] +
                               [str(REPO / x) for x in RTL_SRC] +
                               [str(HERE / "stage_probe_tb.sv")],
                               check=True, capture_output=True)
        def one(t):
            n, c, s = t
            local = set()
            return n, s, run_one(n, c, s, local), local
        with cf.ThreadPoolExecutor(max_workers=args.jobs) as ex:
            done = list(ex.map(one, tasks))
        tasks = [(n, cfgs[n], s) for n, s, _, _ in done]
        pre = {(n, s): (R, local) for n, s, R, local in done}
    else:
        pre = {}
    for name, cfg, s in tasks:
        if True:
            if (name, s) in pre:
                R, local = pre[(name, s)]
                cov |= local
            else:
                R = run_one(name, cfg, s, cov)
            results[f"{name}_s{s}"] = R
            c = sum(v["compared"] for v in R.values())
            m = sum(max(v["mismatches"], 0) for v in R.values())
            total_compared += c
            total_mism += m
            bad = {k: v for k, v in R.items() if v["mismatches"] != 0}
            print(f"[{name} seed={s}] compared={c} mismatches={m} "
                  f"{'PASS' if not bad else 'FAIL ' + str(bad)}")

    # comp gain bin: existing dsp_unit bit-true (gain presets can't via top)
    r = subprocess.run([sys.executable, str(HERE / "verify.py"), "dsp_unit"],
                       capture_output=True, text=True)
    if r.returncode == 0:
        cov.add("comp_gain")
    print(f"[dsp_unit comp_gain] {'PASS' if r.returncode == 0 else 'FAIL'}")

    missing = sorted(set(COVERPOINTS) - cov)
    pct = 100.0 * len(cov & set(COVERPOINTS)) / len(COVERPOINTS)
    print(f"\n[COVERAGE] functional {len(cov & set(COVERPOINTS))}/"
          f"{len(COVERPOINTS)} ({pct:.1f}%) missing={missing}")
    print(f"[TOTAL] compared={total_compared} mismatches={total_mism}")
    (HERE / "results.json").write_text(json.dumps(
        dict(results=results, coverage=sorted(cov), missing=missing,
             total_compared=total_compared, total_mismatches=total_mism),
        indent=1))
    return 0 if (not missing and total_mism == 0) else 1


if __name__ == "__main__":
    sys.exit(main())
