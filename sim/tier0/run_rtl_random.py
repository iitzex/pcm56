#!/usr/bin/env python3
"""Tier-0 FIFO randomized RTL runner (Verilator --binary --timing).

Compiles random_top_tb.sv once per config, then runs many seeds with
random drift (exact ppm + accelerated ratios), data patterns, silence /
clock-loss / mid-reset events. Aggregates [RT] lines to build/tier0/
rtl_random_summary.json. Exit nonzero on any failure.
"""
import argparse, itertools, json, os, random, re, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BUILD = ROOT / "build" / "tier0"
RTL = """rtl/i2s_top.sv rtl/i2s_receiver.sv rtl/audio_dsp.sv
rtl/pcm56_transmitter.sv rtl/oversampler_fir.sv rtl/oversampler2_fir.sv
rtl/async_fifo.sv rtl/reset_sync.sv rtl/input_sync.sv rtl/timing_gen.sv
rtl/calib_regs.sv rtl/dc_block.sv rtl/slip_xfade.sv""".split()

# name -> defines
CONFIGS = {
    "nos_aw8":        {},
    "os2_aw8":        {"RT_OS_FACTOR": 2},
    "os4_aw8":        {"RT_OS_FACTOR": 4},
    "lj_os2":         {"RT_FORMAT_I2S": 0, "RT_OS_FACTOR": 2},
    "lj_nos":         {"RT_FORMAT_I2S": 0},
    "rx16":           {"RT_RX_WIDTH": 16},
    "rx20_slot24":    {"RT_RX_WIDTH": 20, "RT_SLOT_BITS": 24},
    "rx16_slot24_os2": {"RT_RX_WIDTH": 16, "RT_SLOT_BITS": 24,
                        "RT_OS_FACTOR": 2},
    "aw7":            {"RT_FIFO_AW": 7},
    "aw6":            {"RT_FIFO_AW": 6},
    "aw12_prod":      {"RT_FIFO_AW": 12, "RT_OS_FACTOR": 2},
    "legacy_prefill0": {"RT_PREFILL": 0},
    "prefill64_aw8":  {"RT_PREFILL": 64},
    "prefill190_aw8": {"RT_PREFILL": 190},   # just below hi watermark 192
    "prefill66_aw8":  {"RT_PREFILL": 66},    # just above lo watermark 64
    "xfade0":         {"RT_XFADE_LOG2": 0},
    "xfade4":         {"RT_XFADE_LOG2": 4},
    "mck2_128fs":     {"RT_MCK_PER_BCK": 2},
    "mck8_512fs_os2": {"RT_MCK_PER_BCK": 8, "RT_OS_FACTOR": 2},
}
PPM = [0, 2, -2, 5, -5, 20, -20, 100, -100, 1000, -1000]
RATIOS = [0.5, 0.7, 0.85, 0.92, 0.99, 1.01, 1.08, 1.15, 1.3, 1.6, 2.0, 3.0]


def compile_cfg(item):
    name, defs = item
    exe = BUILD / f"rt_{name}"
    srcs = [ROOT / f for f in RTL] + [ROOT / "sim/tier0/random_top_tb.sv"]
    if exe.exists() and all(exe.stat().st_mtime > f.stat().st_mtime
                             for f in srcs):
        return name, str(exe), ""
    cmd = ["verilator", "--binary", "--timing", "-j", "2", "-Wno-fatal",
           "--top-module", "random_top_tb",
           "--Mdir", str(BUILD / f"obj_{name}"), "-o", str(exe)]
    cmd += [f"-D{k}={v}" for k, v in defs.items()]
    cmd += RTL + ["sim/tier0/random_top_tb.sv"]
    r = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
    return name, str(exe), ("" if r.returncode == 0 else r.stdout[-2000:] + r.stderr[-2000:])


def make_case(rng, cfg, seed):
    defs = CONFIGS[cfg]
    slot = defs.get("RT_SLOT_BITS", 32)
    nominal = 80.0 * 64 / (slot * 2)      # bck_half ns at nominal Fs
    aw = defs.get("RT_FIFO_AW", 8)
    frames = {6: 1600, 7: 2200, 8: 2800, 12: 7000}[aw]
    pattern = rng.choices([0, 1, 2, 3, 4], [55, 15, 5, 10, 15])[0]
    args = {"seed": seed, "frames": frames, "pattern": pattern,
            "mck_half": 80.0 / defs.get("RT_MCK_PER_BCK", 4)}
    kind = rng.choices(["ppm", "ratio", "switch", "nominal"],
                       [35, 35, 20, 10])[0]
    if cfg in ("prefill190_aw8", "prefill66_aw8"):
        kind = "ppm"
    if kind == "ppm":
        ppm = rng.choice(PPM + [rng.randint(-1000, 1000)])
        args["bck_half"] = nominal / (1 + ppm / 1e6)
        desc = f"ppm={ppm}"
    elif kind == "ratio":
        ratio = rng.choice(RATIOS)
        args["bck_half"] = nominal / ratio
        desc = f"ratio={ratio}"
    elif kind == "switch":
        r1, r2 = rng.choice(RATIOS), rng.choice(RATIOS + [1.0])
        args["bck_half"] = nominal / r1
        args["bck_half2"] = nominal / r2
        args["switch_at"] = rng.randint(600, frames - 800)
        desc = f"switch {r1}->{r2}@{args['switch_at']}"
    else:
        args["bck_half"] = nominal
        desc = "nominal"
    if pattern == 4:
        args["silence_at"] = rng.randint(300, 700)
        args["silence_len"] = rng.choice([100, 1000, 2047, 2048, 2049, 2600])
        args["frames"] = max(frames, args["silence_at"] + args["silence_len"] + 900)
        desc += f" silence@{args['silence_at']}+{args['silence_len']}"
    if rng.random() < 0.15:
        args["clockloss_at"] = rng.randint(600, frames - 700)
        args["clockloss_len"] = rng.choice([10, 20, 50, 200])
        desc += f" clockloss@{args['clockloss_at']}+{args['clockloss_len']}"
    if rng.random() < 0.10:
        args["reset_at"] = rng.randint(600, frames - 700)
        desc += f" reset@{args['reset_at']}"
    return args, desc


RT_RE = re.compile(r"\[RT\] seed=(\d+) pattern=(\d+) out=(\d+) consumed=(\d+) "
                   r"repeats=(\d+) dropped=(\d+) slips=(\d+) drop=(\d+) "
                   r"repeat=(\d+) recenters=(\d+) fill_min=(\d+) "
                   r"fill_max=(\d+) fill_end=(\d+) min_drop_spacing=(\d+) "
                   r"errors=(\d+)")


def run_case(job):
    cfg, exe, seed = job
    rng = random.Random(seed * 7919 + sum(cfg.encode()))
    args, desc = make_case(rng, cfg, seed)
    cmd = [exe] + [f"+{k}={v}" for k, v in args.items()]
    try:
        r = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True,
                           timeout=300)
        out = r.stdout + r.stderr
        m = RT_RE.search(out)
        rec = {"cfg": cfg, "seed": seed, "desc": desc, "args": args,
               "rc": r.returncode, "pass": "[RT] PASS" in out}
        if m:
            keys = ["seed", "pattern", "out", "consumed", "repeats",
                    "dropped", "slips", "drop", "repeat", "recenters",
                    "fill_min", "fill_max", "fill_end", "min_drop_spacing",
                    "errors"]
            rec.update({k: int(v) for k, v in zip(keys, m.groups())})
        if not rec["pass"]:
            rec["log_tail"] = out[-3000:]
        return rec
    except subprocess.TimeoutExpired:
        return {"cfg": cfg, "seed": seed, "desc": desc, "args": args,
                "rc": -1, "pass": False, "log_tail": "TIMEOUT"}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seeds-per-config", type=int, default=18)
    ap.add_argument("--jobs", type=int, default=3)
    ap.add_argument("--configs", default="")
    a = ap.parse_args()
    BUILD.mkdir(parents=True, exist_ok=True)
    cfgs = {k: v for k, v in CONFIGS.items()
            if not a.configs or k in a.configs.split(",")}
    with ThreadPoolExecutor(a.jobs) as ex:
        compiled = list(ex.map(compile_cfg, cfgs.items()))
    exes = {}
    for name, exe, err in compiled:
        if err:
            print(f"[COMPILE FAIL] {name}\n{err}")
            return 1
        exes[name] = exe
        print(f"[COMPILE OK] {name}")
    jobs = [(cfg, exes[cfg], seed) for cfg in cfgs
             for seed in range(1, a.seeds_per_config + 1)]
    results = []
    with ThreadPoolExecutor(a.jobs) as ex:
        for i, rec in enumerate(ex.map(run_case, jobs), 1):
            results.append(rec)
            if not rec["pass"]:
                print(f"[FAIL] {rec['cfg']} seed={rec['seed']} {rec['desc']}")
            if i % 50 == 0:
                print(f"... {i}/{len(jobs)} done, "
                      f"fails={sum(not r['pass'] for r in results)}")
    fails = [r for r in results if not r["pass"]]
    agg = {
        "runs": len(results), "fails": len(fails),
        "configs": list(cfgs),
        "total_out_frames": sum(r.get("out", 0) for r in results),
        "total_consumed": sum(r.get("consumed", 0) for r in results),
        "total_slips": sum(r.get("slips", 0) for r in results),
        "total_drop_slips": sum(r.get("drop", 0) for r in results),
        "total_repeat_slips": sum(r.get("repeat", 0) for r in results),
        "total_repeats": sum(r.get("repeats", 0) for r in results),
        "total_dropped": sum(r.get("dropped", 0) for r in results),
        "total_recenters": sum(r.get("recenters", 0) for r in results),
        "failures": fails, "results": results,
    }
    (BUILD / "rtl_random_summary.json").write_text(json.dumps(agg, indent=1))
    print(f"[RTL-RANDOM] runs={agg['runs']} fails={agg['fails']} "
          f"out_frames={agg['total_out_frames']} slips={agg['total_slips']} "
          f"(drop={agg['total_drop_slips']} repeat={agg['total_repeat_slips']}) "
          f"recenters={agg['total_recenters']}")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
