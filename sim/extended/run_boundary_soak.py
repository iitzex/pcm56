#!/usr/bin/env python3
"""Boundary (24 seeds x OS/prefill/NOS) + soak (2 x 60k frames, +/- ppm)."""
import concurrent.futures as cf
import json, os, subprocess, sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
EXT = ROOT / "build/extended"
T = Path(os.environ.get("FPGA_APT", Path.home() / "workspace/tools/fpga-apt/usr"))
RTL = ("rtl/i2s_top.sv rtl/i2s_receiver.sv rtl/audio_dsp.sv "
       "rtl/pcm56_transmitter.sv rtl/oversampler_fir.sv rtl/async_fifo.sv "
       "rtl/reset_sync.sv rtl/input_sync.sv rtl/timing_gen.sv").split()

def compile_all():
    (EXT / "bin").mkdir(parents=True, exist_ok=True)
    for name, tb, defs in [("boundary", "boundary_tb.sv", []),
                           ("boundary_pf", "boundary_tb.sv", ["-DEXT_PREFILL"]),
                           ("boundary_nos", "boundary_tb.sv", ["-DEXT_NOS"]),
                           ("soak", "soak_tb.sv", [])]:
        cmd = [str(T/"bin/iverilog"), f"-B{T}/lib/x86_64-linux-gnu/ivl",
               "-g2012"] + defs + ["-o", str(EXT/f"bin/{name}.vvp")] + \
              [str(ROOT/r) for r in RTL] + [str(ROOT/f"sim/extended/{tb}")]
        subprocess.run(cmd, check=True)

def run(job):
    kind, seed, variant, extra = job
    p = subprocess.run([str(T/"bin/vvp"), str(EXT/f"bin/{variant}.vvp"),
                        f"+seed={seed}"] + extra,
                       capture_output=True, text=True, timeout=1800)
    tag = "[BND]" if kind == "boundary" else "[SOAK]"
    lines = [l for l in p.stdout.splitlines() if f"{tag} seed=" in l]
    return dict(kind=kind, seed=seed, variant=variant, extra=extra,
                ok=p.returncode == 0 and f"{tag} PASS" in p.stdout,
                summary=lines[0] if lines else p.stdout[-1000:])

def main():
    compile_all()
    jobs = [("boundary", 2001+i,
             ["boundary", "boundary_pf", "boundary_nos"][i % 3], [])
            for i in range(24)]
    jobs += [("soak", 3001, "soak", ["+ppm=50"]),
             ("soak", 3002, "soak", ["+ppm=-80"])]
    with cf.ThreadPoolExecutor(max_workers=3) as ex:
        res = list(ex.map(run, jobs))
    for r in res:
        print(r["summary"], "OK" if r["ok"] else "FAIL", r["variant"],
              r["extra"], flush=True)
    (EXT/"boundary_soak_results.json").write_text(json.dumps(res, indent=1))
    n = sum(r["ok"] for r in res)
    print(f"BOUNDARY+SOAK {n}/{len(res)} PASS")
    return 0 if n == len(res) else 1

if __name__ == "__main__":
    sys.exit(main())
