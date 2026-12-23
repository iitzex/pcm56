#!/usr/bin/env python3
"""RTL code coverage (line/branch/toggle) via Verilator.

本機 verilator 5.020 限制:
- 不認得 rtl/jtagg_calib_loader.sv 的 PROCASSINIT lint 註解
  -> 在 scratch 副本把該註解換成 UNUSEDSIGNAL (不動 repo)。
- --binary 產生的 main 不寫 coverage.dat, 且不支援
  +verilator+coverage+file -> 自備 main.cpp 呼叫 VerilatedCov::write。

Harness: repo 既有 sim/tier0/random_top_tb.sv (多 config x seed x pattern)
+ sim/coverage/cov_hil.sv (HIL/calib 路徑) + harness_top/harness_unit。
cov_unit.sv 已與新 RTL 脫節 (precomp 係數/calib addr9 格式改變, 626 errors),
不納入; 其覆蓋目標改由 random_top_tb + cov_hil + 本 random_test 的
functional bins 承擔, 差異在報告列明。

Usage: python3 codecov.py [--seeds N]
"""
import argparse
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
SCRATCH = HERE / "covbuild"
SRC = SCRATCH / "src"

RTL = """rtl/i2s_top.sv rtl/i2s_receiver.sv rtl/audio_dsp.sv
rtl/pcm56_transmitter.sv rtl/oversampler_fir.sv rtl/oversampler2_fir.sv
rtl/async_fifo.sv rtl/reset_sync.sv rtl/input_sync.sv rtl/timing_gen.sv
rtl/calib_regs.sv rtl/dc_block.sv rtl/slip_xfade.sv
rtl/jtagg_calib_loader.sv""".split()
JTAGG = [str(HERE / "covbuild/jtagg" / f) for f in
         ("ecp5_jtagg_ila.v", "ecp5_jtagg_debug.v", "datapath_ila_bram.v")]
TARGETS = [
    "rtl/i2s_top.sv", "rtl/i2s_receiver.sv", "rtl/audio_dsp.sv",
    "rtl/pcm56_transmitter.sv", "rtl/oversampler_fir.sv",
    "rtl/oversampler2_fir.sv", "rtl/async_fifo.sv", "rtl/reset_sync.sv",
    "rtl/input_sync.sv", "rtl/timing_gen.sv", "rtl/calib_regs.sv",
    "rtl/dc_block.sv", "rtl/slip_xfade.sv", "rtl/jtagg_calib_loader.sv",
    "sim/hil/pcm56_ila_top.sv",
]

MAIN_CPP = """
#include "verilated.h"
#include "verilated_cov.h"
#include "V%s.h"
int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    V%s* top = new V%s;
    while (!Verilated::gotFinish()) {
        top->eval();
        if (!top->eventsPending()) break;
        uint64_t nxt = top->nextTimeSlot();
        if (nxt > Verilated::time()) Verilated::timeInc(nxt - Verilated::time());
    }
    top->final();
    VerilatedCov::write("coverage.dat");
    return 0;
}
"""


def setup_scratch():
    if SRC.exists():
        return  # reuse scratch + built binaries
    (SCRATCH / "ecp5").mkdir(parents=True)
    shutil.copytree(REPO, SRC, ignore=shutil.ignore_patterns(
        "build", ".git", "__pycache__"))
    jtagg = Path(os.environ.get("ECP5_JTAGG",
                 REPO.parent.parent / "ecp5/ecp5-JTAGG"))
    (SCRATCH / "ecp5/ecp5-JTAGG").symlink_to(jtagg)
    # verilator 5.020 不認得 PROCASSINIT lint code
    p = SRC / "rtl/jtagg_calib_loader.sv"
    p.write_text(p.read_text().replace("PROCASSINIT", "UNUSEDSIGNAL"))


def build(name, top, srcs, defs):
    exe = SCRATCH / f"bin_{name}"
    if exe.exists():
        return exe
    main = SCRATCH / f"main_{name}.cpp"
    main.write_text(MAIN_CPP % (top, top, top))
    cmd = ["verilator", "--cc", "--exe", "--build", "--timing", "-j", "4",
           "--coverage", "--coverage-max-width", "16384", "-Wno-fatal",
           "--top-module", top, "--Mdir", str(SCRATCH / f"obj_{name}"),
           "-o", str(exe), str(main)]
    cmd += [f"-D{d}" for d in defs] + srcs
    r = subprocess.run(cmd, cwd=SRC, capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit(f"build {name} failed:\n{r.stdout[-2000:]}\n{r.stderr[-2000:]}")
    return exe


def run(name, exe, plusargs):
    datdir = SCRATCH / "dat"
    datdir.mkdir(exist_ok=True)
    cov = datdir / "coverage.dat"
    if cov.exists():
        cov.unlink()
    r = subprocess.run([str(exe)] + plusargs, cwd=datdir,
                       capture_output=True, text=True, timeout=3600)
    dat = datdir / f"{name}.dat"
    if cov.exists():
        cov.replace(dat)
    ok = r.returncode == 0 and dat.exists()
    tail = (r.stdout + r.stderr).strip().splitlines()[-1:] or [""]
    print(f"[COV] {name}: rc={r.returncode} dat={dat.exists()} {tail[0][:100]}")
    return dat if ok else None


def parse_dat(path):
    pts = {}
    for raw in Path(path).read_text(errors="replace").splitlines():
        m = re.match(r"C '(.*)' (\d+)\s*$", raw)
        if not m:
            continue
        kv = {}
        for tok in m.group(1).split("\x01"):
            if "\x02" in tok:
                k, v = tok.split("\x02", 1)
                kv[k] = v
        key = (kv.get("f", "?"), int(kv.get("l", "0")),
               kv.get("page", "").split("/")[0], kv.get("o", ""),
               kv.get("S", ""))
        pts[key] = pts.get(key, 0) + int(m.group(2))
    return pts


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seeds", type=int, default=3)
    args = ap.parse_args()
    setup_scratch()

    jobs = []
    # random_top_tb configs (defines via RT_* params in TB)
    cfgs = {
        "os2": {"RT_OS_FACTOR": "2"}, "os4": {"RT_OS_FACTOR": "4"},
        "nos_lj": {"RT_OS_FACTOR": "1", "RT_FORMAT_I2S": "0"},
        "aw7": {"RT_FIFO_AW": "7", "RT_OS_FACTOR": "2"},
        "mck2": {"RT_MCK_PER_BCK": "2", "RT_OS_FACTOR": "2"},
    }
    for cfg, defs in cfgs.items():
        dlist = [f"{k}={v}" for k, v in defs.items()]
        for seed in range(args.seeds):
            for pattern in (3, 4):
                jobs.append((f"rand_{cfg}_s{seed}_p{pattern}", "random_top_tb",
                             RTL + ["sim/tier0/random_top_tb.sv"], dlist,
                             [f"+seed={seed}", "+frames=1800",
                              f"+pattern={pattern}", "+silence_at=600",
                              "+silence_len=700", "+clockloss_at=1200",
                              "+clockloss_len=40", "+reset_at=1800"]))
    # HIL / calib paths
    for suffix, extra in [("", []), ("_os4", ["OS4=1"]),
                          ("_src1", ["COV_SRC=1"]), ("_src2", ["COV_SRC=2"]),
                          ("_src3", ["COV_SRC=3"])]:
        jobs.append((f"cov_hil{suffix}", "cov_hil",
                     RTL + JTAGG + ["sim/coverage/cov_hil.sv",
                                    "sim/hil/pcm56_ila_top.sv",
                                    "sim/hil/jitter_monitor.sv"],
                     ["SIM", "CALIB_WR_PORTS", "ENABLE_OS=1",
                      "ENABLE_FIFO=1"] + extra, []))
    # inverse-sinc on/off + headroom variants (i2s_top defaults via defines)
    for nm, defs in [("rand_is_os2", ["RT_OS_FACTOR=2", "INVERSE_SINC=1"]),
                     ("rand_is_nohr_os4", ["RT_OS_FACTOR=4", "INVERSE_SINC=1",
                                           "INVERSE_SINC_NO_HEADROOM=1"])]:
        for seed in range(args.seeds):
            jobs.append((f"{nm}_s{seed}", "random_top_tb",
                         RTL + ["sim/tier0/random_top_tb.sv"], defs,
                         [f"+seed={seed}", "+frames=1800", "+pattern=3",
                          "+silence_at=600", "+silence_len=700",
                          "+clockloss_at=1200", "+clockloss_len=40",
                          "+reset_at=1800"]))
    # harness_top hangs under verilator 5.020 timing main loop: skipped,
    # its paths are covered by random_top_tb configs above.
    jobs.append(("harness_unit", "harness_unit",
                 ["rtl/slip_xfade.sv", "sim/hil/jitter_monitor.sv",
                  "sim/tier0/coverage/harness_unit.sv"], [], []))

    union = {}
    built = {}
    for name, top, srcs, defs, plusargs in jobs:
        bkey = (top, tuple(defs))
        if bkey not in built:
            built[bkey] = build(name, top, srcs, defs)
        dat = run(name, built[bkey], plusargs)
        if dat:
            for k, v in parse_dat(dat).items():
                union[k] = union.get(k, 0) + v

    print("\n[COV] per-file coverage (union):")
    summary = {}
    for tgt in TARGETS:
        src_lines = (SRC / tgt).read_text().splitlines()
        row, uncovered = [], []
        for page in ("v_line", "v_branch", "v_toggle"):
            pts = {k: v for k, v in union.items()
                   if k[0] == tgt and k[2] == page}
            if not pts:
                row.append(f"{page} n/a")
                continue
            hit = sum(1 for v in pts.values() if v > 0)
            row.append(f"{page} {hit}/{len(pts)} ({100.0*hit/len(pts):.1f}%)")
            summary.setdefault(tgt, {})[page] = [hit, len(pts)]
            for (f_, l, pg, o, s), v in sorted(pts.items()):
                if v == 0:
                    txt = src_lines[l - 1].strip()[:80] \
                        if 1 <= l <= len(src_lines) else "??"
                    uncovered.append(f"{page} L{l} o={o} {txt}")
        print(f"  {tgt:34s} {'; '.join(row)}")
        for u in uncovered[:15]:
            print(f"      uncovered {u}")
        if len(uncovered) > 15:
            print(f"      ... and {len(uncovered) - 15} more")
        summary[tgt]["uncovered"] = uncovered
    import json
    (HERE / "codecov.json").write_text(json.dumps(summary, indent=1))
    return 0


if __name__ == "__main__":
    sys.exit(main())
