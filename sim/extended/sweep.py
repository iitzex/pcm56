#!/usr/bin/env python3
"""Extended random sweep: N seeds (default 120, seeds 1001..) x random
config (format I2S/LJ, OS/NOS, INVERSE_SINC, FIFO_PREFILL, RX_WIDTH/
SLOT_BITS, MCK ratio, input ppm offset, BCK phase), bit-true stage
compare (drift-tolerant FIFO stage) + async FIFO unit random per seed.
Config generation is deterministic (master seed 20261216); each run's
seed/config is recorded in build/extended/sweep_results.json."""
import concurrent.futures as cf
import json, math, os, random, subprocess, sys, time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
EXT = ROOT / "build/extended"
T = Path(os.environ.get("FPGA_APT", Path.home() / "workspace/tools/fpga-apt/usr"))
IVERILOG = [str(T/"bin/iverilog"), f"-B{T}/lib/x86_64-linux-gnu/ivl"]
VVP = str(T/"bin/vvp")
RTL = ("rtl/i2s_top.sv rtl/i2s_receiver.sv rtl/audio_dsp.sv "
       "rtl/pcm56_transmitter.sv rtl/oversampler_fir.sv rtl/async_fifo.sv "
       "rtl/reset_sync.sv rtl/input_sync.sv rtl/timing_gen.sv").split()
MAX24 = (1 << 23) - 1
MIN24 = -(1 << 23)

def build(random_frames, seed):
    frames = [(0, 0)] * 20
    frames += [(0x400000, 0)] + [(0, 0)] * 15
    frames += [(0, -0x400000)] + [(0, 0)] * 15
    frames += [(MAX24, MIN24)] * 15 + [(MIN24, MAX24)] * 15
    frames += [(1, -1), (-1, 1), (255, -255), (-256, 256)] * 4
    rng = random.Random(seed)
    frames += [(rng.randint(MIN24, MAX24), rng.randint(MIN24, MAX24))
               for _ in range(random_frames // 2)]
    for i in range(60):
        frames.append((int(0.9*MAX24*math.sin(2*math.pi*0.07*i)),
                       int(0.9*MAX24*math.sin(2*math.pi*0.13*i + 1.0))))
    frames += [(0, 0)] * 70
    return frames

def variant_src(cfg):
    src = (ROOT/"sim/bittrue/stage_dump_tb.sv").read_text()
    repl = [
        ("localparam int FORMAT_I2S = 0;", f"localparam int FORMAT_I2S = {cfg['fmt']};"),
        ("localparam int FORMAT_I2S = 1;", f"localparam int FORMAT_I2S = {cfg['fmt']};"),
        ("localparam int ENABLE_OS = 0;", f"localparam int ENABLE_OS = {cfg['os']};"),
        ("localparam int ENABLE_OS = 1;", f"localparam int ENABLE_OS = {cfg['os']};"),
        ("localparam int MCK_PER_BCK = 8;", f"localparam int MCK_PER_BCK = {cfg['mck_per_bck']};"),
        ("localparam int MCK_PER_BCK = 2;", f"localparam int MCK_PER_BCK = {cfg['mck_per_bck']};"),
        ("localparam int MCK_PER_BCK = 4;", f"localparam int MCK_PER_BCK = {cfg['mck_per_bck']};"),
        ("localparam int INVERSE_SINC = 1;", f"localparam int INVERSE_SINC = {cfg['inv_sinc']};"),
        ("localparam int INVERSE_SINC = 0;", f"localparam int INVERSE_SINC = {cfg['inv_sinc']};"),
        ("localparam int FIFO_PREFILL = 64;", f"localparam int FIFO_PREFILL = {cfg['prefill']};"),
        ("localparam int FIFO_PREFILL = 0;", f"localparam int FIFO_PREFILL = {cfg['prefill']};"),
        ("localparam int RX_WIDTH = 20;", f"localparam int RX_WIDTH = {cfg['rx']};"),
        ("localparam int SLOT_BITS = 24;", f"localparam int SLOT_BITS = {cfg['slot']};"),
        ("localparam int RX_WIDTH = 24;", f"localparam int RX_WIDTH = {cfg['rx']};"),
        ("localparam int SLOT_BITS = 32;", f"localparam int SLOT_BITS = {cfg['slot']};"),
    ]
    for a, b in repl:
        src = src.replace(a, b)
    return src

def compile_variant(cfg):
    key = (f"f{cfg['fmt']}_os{cfg['os']}_m{cfg['mck_per_bck']}"
           f"_is{cfg['inv_sinc']}_pf{cfg['prefill']}_rx{cfg['rx']}_sl{cfg['slot']}")
    (EXT/"bin").mkdir(parents=True, exist_ok=True)
    vvp = EXT/"bin"/f"stage_{key}.vvp"
    if vvp.exists():
        return vvp
    tb = EXT/"bin"/f"stage_{key}.sv"
    tb.write_text(variant_src(cfg))
    cmd = IVERILOG + ["-g2012", "-DENABLE_OS=1", "-DENABLE_FIFO=1",
                      "-o", str(vvp)] + [str(ROOT/r) for r in RTL] + [str(tb)]
    p = subprocess.run(cmd, capture_output=True, text=True)
    if p.returncode != 0:
        raise RuntimeError(f"compile {key}: {p.stderr[-2000:]}")
    return vvp

def make_configs(n=120):
    rng = random.Random(20261216)
    cfgs = []
    for i in range(n):
        seed = 1001 + i
        fmt = rng.choice([1, 1, 1, 0])
        os_ = rng.choice([1, 1, 1, 0])
        inv_sinc = rng.choice([0, 0, 1]) if os_ else 0
        prefill = rng.choice([0, 0, 16, 64, 128])
        if fmt == 1:
            rx, slot = rng.choice([(24,32),(24,32),(20,32),(16,32),(20,24),(16,24)])
        else:
            rx, slot = 24, 32
        mck_per_bck = rng.choice([4, 4, 4, 2, 8])
        r = rng.random()
        if r < 0.5:
            ppm = rng.uniform(-200, 200)
        elif r < 0.8:
            ppm = rng.uniform(-2000, 2000)
        else:
            ppm = rng.choice([-1, 1]) * rng.uniform(2000, 12000)
        cfgs.append(dict(seed=seed, fmt=fmt, os=os_, inv_sinc=inv_sinc,
                         prefill=prefill, rx=rx, slot=slot,
                         mck_per_bck=mck_per_bck, ppm=round(ppm, 1),
                         phase=round(rng.uniform(0, 159), 1),
                         rand_frames=rng.choice([150, 200, 250, 300])))
    return cfgs

def run_one(cfg):
    t0 = time.time()
    d = EXT/"runs"/f"seed{cfg['seed']}"
    d.mkdir(parents=True, exist_ok=True)
    frames = build(cfg["rand_frames"], cfg["seed"])
    with (d/"stimulus.hex").open("w") as f:
        f.write(f"{len(frames):06x}\n")
        for l, r in frames:
            f.write(f"{l & 0xFFFFFF:06x}\n{r & 0xFFFFFF:06x}\n")
        for _ in range(max(0, 32768*2 - len(frames)*2)):
            f.write("000000\n")
    with (d/"stimulus.csv").open("w") as f:
        f.write("idx left right\n")
        for i, (l, r) in enumerate(frames):
            f.write(f"{i} {l} {r}\n")
    vvp = compile_variant(cfg)
    mck_half = {2: 40.0, 4: 20.0, 8: 10.0}[cfg["mck_per_bck"]]
    bck_half = 80.0 * 64.0 / (cfg["slot"]*2) / (1.0 + cfg["ppm"]/1e6)
    p = subprocess.run([VVP, str(vvp), f"+outdir={d}", f"+mck_half={mck_half}",
                        f"+bck_half={bck_half:.6f}", f"+bck_phase={cfg['phase']}"],
                       capture_output=True, text=True, timeout=300)
    if p.returncode != 0:
        return {**cfg, "ok": False, "stage": "vvp",
                "log": (p.stdout+p.stderr)[-1500:], "frames": len(frames),
                "secs": round(time.time()-t0, 1)}
    cmp_cmd = [sys.executable, str(ROOT/"sim/bittrue/compare.py"),
               "--dir", str(d), "--mode", "os" if cfg["os"] else "nos",
               "--drift", "--rx-width", str(cfg["rx"])]
    if cfg["inv_sinc"]:
        cmp_cmd.append("--inverse-sinc")
    p = subprocess.run(cmp_cmd, capture_output=True, text=True, timeout=300)
    ok = p.returncode == 0 and "PASS: all stages" in p.stdout
    pf = subprocess.run([VVP, str(EXT/"bin/async_fifo_tb.vvp"),
                         f"+seed={cfg['seed']}"],
                        capture_output=True, text=True, timeout=120)
    fifo_ok = pf.returncode == 0 and "PASS" in pf.stdout
    return {**cfg, "ok": bool(ok and fifo_ok), "bittrue_ok": bool(ok),
            "fifo_ok": bool(fifo_ok), "frames": len(frames),
            "log": p.stdout if not ok else "",
            "fifo_log": pf.stdout[-500:] if not fifo_ok else "",
            "secs": round(time.time()-t0, 1)}

def main():
    n = int(sys.argv[1]) if len(sys.argv) > 1 else 120
    cfgs = make_configs(n)
    keys = {}
    for c in cfgs:
        keys[(c['fmt'], c['os'], c['mck_per_bck'], c['inv_sinc'],
              c['prefill'], c['rx'], c['slot'])] = c
    with cf.ThreadPoolExecutor(max_workers=4) as ex:
        list(ex.map(compile_variant, keys.values()))
    fifo_vvp = EXT/"bin/async_fifo_tb.vvp"
    if not fifo_vvp.exists():
        subprocess.run(IVERILOG + ["-g2012", "-o", str(fifo_vvp),
                                   str(ROOT/"rtl/async_fifo.sv"),
                                   str(ROOT/"sim/async_fifo_tb.sv")], check=True)
    print(f"{len(cfgs)} seeds, {len(keys)} compiled variants", flush=True)
    results = []
    with cf.ThreadPoolExecutor(max_workers=4) as ex:
        for i, res in enumerate(ex.map(run_one, cfgs)):
            results.append(res)
            print(f"[{i+1}/{len(cfgs)}] seed={res['seed']} ok={res['ok']} "
                  f"fmt={'I2S' if res['fmt'] else 'LJ'} os={res['os']} "
                  f"is={res['inv_sinc']} pf={res['prefill']} "
                  f"rx={res['rx']}/{res['slot']} mck={res['mck_per_bck']} "
                  f"ppm={res['ppm']}", flush=True)
            if not res["ok"]:
                print(res.get("log", ""), res.get("fifo_log", ""), flush=True)
    EXT.mkdir(parents=True, exist_ok=True)
    (EXT/"sweep_results.json").write_text(json.dumps(results, indent=1))
    npass = sum(r["ok"] for r in results)
    print(f"SWEEP {npass}/{len(results)} PASS")
    return 0 if npass == len(results) else 1

if __name__ == "__main__":
    sys.exit(main())
