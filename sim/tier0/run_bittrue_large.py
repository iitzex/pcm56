#!/usr/bin/env python3
"""Large stage bit-true runs via Verilator stage_dump_tb (cond/xfade exact).

4 cases x ~30k stimulus frames: nominal legacy, nominal centered
(BT_PREFILL, AW7 prefill=half), centered drift slow (repeats), centered
drift fast (drops). Each compare.py must PASS all stages exact.
"""
import subprocess, sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BUILD = ROOT / "build" / "tier0"
RTL = """rtl/i2s_top.sv rtl/i2s_receiver.sv rtl/audio_dsp.sv
rtl/pcm56_transmitter.sv rtl/oversampler_fir.sv rtl/oversampler2_fir.sv
rtl/async_fifo.sv rtl/reset_sync.sv rtl/input_sync.sv rtl/timing_gen.sv
rtl/calib_regs.sv rtl/dc_block.sv rtl/slip_xfade.sv""".split()
CASES = [
    ("large_nominal", "stage_dump", [], 101, []),
    ("large_pf_nominal", "stage_dump_pf", ["-DBT_PREFILL"], 202, []),
    ("large_pf_slow", "stage_dump_pf", ["-DBT_PREFILL"], 303,
     ["+bck_half=88", "--drift"]),
    ("large_pf_fast", "stage_dump_pf", ["-DBT_PREFILL"], 404,
     ["+bck_half=72", "--drift"]),
]


def compile_exe(item):
    name, defs = item
    exe = BUILD / name
    srcs = [ROOT / f for f in RTL] + [ROOT / "sim/bittrue/stage_dump_tb.sv"]
    if exe.exists() and all(exe.stat().st_mtime > f.stat().st_mtime
                             for f in srcs):
        return name, ""
    cmd = ["verilator", "--binary", "--timing", "-j", "2", "-Wno-fatal",
           "-DENABLE_OS=1", "-DENABLE_FIFO=1"] + defs + [
           "--top-module", "stage_dump_tb",
           "--Mdir", str(BUILD / f"obj_{name}"), "-o", str(exe)]
    cmd += RTL + ["sim/bittrue/stage_dump_tb.sv"]
    r = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
    return name, ("" if r.returncode == 0 else r.stdout[-1500:] + r.stderr[-1500:])


def run_case(case):
    name, exe, _defs, seed, extra = case
    outdir = BUILD / f"bt_{name}"
    outdir.mkdir(parents=True, exist_ok=True)
    subprocess.run(["python3", "sim/bittrue/gen_stimulus.py", str(outdir),
                    "30000", str(seed)], cwd=ROOT, capture_output=True)
    plus = [a for a in extra if a.startswith("+")]
    drift = ["--drift"] if "--drift" in extra else []
    r = subprocess.run([str(BUILD / exe), f"+outdir={outdir}"] + plus,
                       cwd=ROOT, capture_output=True, text=True)
    c = subprocess.run(["python3", "sim/bittrue/compare.py", "--dir",
                        str(outdir), "--mode", "os"] + drift,
                       cwd=ROOT, capture_output=True, text=True)
    slips = sum(1 for line in (outdir / "cond.txt").read_text().splitlines()
                if line.split()[3] == "1")
    cond = sum(1 for _ in (outdir / "cond.txt").open())
    return name, cond, slips, c.stdout, c.returncode


def main():
    BUILD.mkdir(parents=True, exist_ok=True)
    with ThreadPoolExecutor(2) as ex:
        for name, err in ex.map(compile_exe,
                                [("stage_dump", []),
                                 ("stage_dump_pf", ["-DBT_PREFILL"])]):
            if err:
                print(f"[COMPILE FAIL] {name}\n{err}")
                return 1
    total_cond = total_slips = rc = 0
    with ThreadPoolExecutor(3) as ex:
        for name, cond, slips, out, crc in ex.map(run_case, CASES):
            print(f"== {name}: cond_frames={cond} slips={slips}")
            print(out)
            total_cond += cond
            total_slips += slips
            rc |= crc
    print(f"[BITTRUE-LARGE] cases={len(CASES)} cond_frames={total_cond} "
          f"slips={total_slips} {'PASS' if rc == 0 else 'FAIL'}")
    return rc


if __name__ == "__main__":
    sys.exit(main())
