#!/usr/bin/env python3
"""逐階段 bit-to-bit 驗證: 軟體模型 (stages.py) vs RTL stage dump。

模式: os2 / os2_is / os4 / os4_is / os2_is_dc_comp
每模式: gen_stimulus (既有 stimulus: impulse/DC/LSB/random/sine) ->
iverilog stage_probe_tb -> dumps -> 每階段餵 RTL 上一階段 dump,
輸出與 RTL 下一階段 dump exact 比對 (lag 對齊啟動偏移)。
Exit nonzero 若任一階段 mismatch。
"""
import json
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

MODES = {
    "os2":            dict(defs=[], os4=False, isinc=False, dc=False, comp=False),
    "os2_is":         dict(defs=["BT_IS"], os4=False, isinc=True, dc=False, comp=False),
    "os4":            dict(defs=["OS4"], os4=True, isinc=False, dc=False, comp=False),
    "os4_is":         dict(defs=["OS4", "BT_IS"], os4=True, isinc=True, dc=False, comp=False),
    "os2_is_dc_comp": dict(defs=["BT_IS", "BT_DC", "BT_COMP"], os4=False,
                           isinc=True, dc=True, comp=True),
    # slow input (bck_half 88 vs nominal 80): FIFO repeats -> slip events,
    # slip_xfade actually fades; fifo stage checked as repeat-only sequence
    "os2_drift":      dict(defs=[], os4=False, isinc=False, dc=False,
                           comp=False, vvp_args=["+bck_half=88"], drift=True),
}
# TB BT_COMP presets
COMP_KW = dict(comp_en=True, glitch_en=True, off_l=300, off_r=-200,
               glitch_l=150, glitch_r=-100)


def load(dump, name, skip_header=False):
    rows = []
    for line in (dump / name).read_text().splitlines():
        if skip_header:
            skip_header = False
            continue
        if line.strip():
            rows.append([int(v) for v in line.split()])
    return rows


def compare(name, expected, actual, lag_range=range(-4, 401)):
    best = None
    for lag in lag_range:
        pairs = [(expected[i - lag], actual[i])
                 for i in range(len(actual)) if 0 <= i - lag < len(expected)]
        if len(pairs) < 50:
            continue
        mism = [(i, e, a) for i, (e, a) in enumerate(pairs) if e != a]
        score = (len(mism), abs(lag))
        if best is None or score < best[0]:
            best = (score, lag, pairs, mism)
    if best is None:
        print(f"[{name}] FAIL: no alignment (exp={len(expected)} act={len(actual)})")
        return dict(stage=name, ok=False, compared=0, lag=None, mismatches=-1)
    _, lag, pairs, mism = best
    ok = not mism
    print(f"[{name}] {'PASS' if ok else 'FAIL'}: compared={len(pairs)} "
          f"lag={lag} mismatches={len(mism)}")
    for i, e, a in mism[:3]:
        print(f"    mismatch[{i}]: expected={e} actual={a}")
    return dict(stage=name, ok=ok, compared=len(pairs), lag=lag,
                mismatches=len(mism))


def compare_fifo_drift(rx, fifo_out):
    """fifo_out must be rx sequence with only repeats (slow input)."""
    best = None
    for start in range(0, 40):
        i, repeats, bad = start, 0, 0
        prev = None
        for frame in fifo_out:
            if prev is not None and frame == prev and \
                    (i >= len(rx) or rx[i] != frame):
                repeats += 1
                continue
            while i < len(rx) and rx[i] != frame:
                i += 1
            if i >= len(rx):
                bad += 1
            else:
                i += 1
            prev = frame
        score = (bad, repeats)
        if best is None or score < best[0]:
            best = (score, start, repeats, bad)
    _, start, repeats, bad = best
    ok = bad == 0 and repeats > 0
    print(f"[fifo rx->fifo_out drift] {'PASS' if ok else 'FAIL'}: "
          f"fifo_out={len(fifo_out)} start={start} repeats={repeats} "
          f"unmatched={bad}")
    return dict(stage="fifo rx->fifo_out drift", ok=ok,
                compared=len(fifo_out), lag=start, mismatches=bad)


def run_dsp_unit():
    """audio_dsp unit: compensation gain non-zero (top presets can't)."""
    dump = HERE / "dumps" / "dsp_unit"
    dump.mkdir(parents=True, exist_ok=True)
    subprocess.run(["iverilog", "-g2012", "-o", str(dump / "tb.vvp"),
                    str(REPO / "rtl/audio_dsp.sv"),
                    str(HERE / "dsp_unit_tb.sv")], check=True)
    subprocess.run(["vvp", str(dump / "tb.vvp"), f"+outdir={dump}"],
                   check=True, capture_output=True)
    rows, outs = [], []
    for line in (dump / "dsp_unit.txt").read_text().splitlines():
        p = line.split()
        if p[0] == "out":
            outs.append((int(p[2]), int(p[3])))
        else:
            rows.append([int(v) for v in p])
    comp = Compensation(comp_en=True, glitch_en=True, off_l=300, off_r=-200,
                        gain_pos_l=5000, gain_neg_l=-3000,
                        gain_pos_r=-4000, gain_neg_r=6000,
                        glitch_l=150, glitch_r=-100)
    exp_xc = [comp.push(r[2], r[3]) for r in rows]
    act_xc = [(r[4], r[5]) for r in rows]
    R = [compare("compensation(gain) in->xc", exp_xc, act_xc, range(0, 1))]
    q = Quantizer()
    first = rows[0]
    q.set_lfsr_state(first[10], first[11], first[12], first[13])
    exp_out, prev_cycle = [], first[1]
    for row in rows:
        q.advance(row[1] - prev_cycle)
        prev_cycle = row[1]
        exp_out.append(q.push(row[4], row[5]))
    R.append(compare("quantizer xc->out (unit)", exp_out, outs, range(0, 1)))
    return R


def run_mode(mode, cfg):
    dump = HERE / "dumps" / mode
    dump.mkdir(parents=True, exist_ok=True)
    subprocess.run([sys.executable, str(REPO / "sim/bittrue/gen_stimulus.py"),
                    str(dump)], check=True, capture_output=True)
    defs = ["ENABLE_OS=1", "ENABLE_FIFO=1"] + cfg["defs"]
    cmd = (["iverilog", "-g2012"] + [f"-D{d}" for d in defs] +
           ["-o", str(dump / "tb.vvp")] +
           [str(REPO / s) for s in RTL_SRC] +
           [str(HERE / "stage_probe_tb.sv")])
    subprocess.run(cmd, check=True)
    subprocess.run(["vvp", str(dump / "tb.vvp"), f"+outdir={dump}"] +
                   cfg.get("vvp_args", []), check=True, capture_output=True)

    stim = [(r[1], r[2]) for r in load(dump, "stimulus.csv", True)]
    rx = [(r[1], r[2]) for r in load(dump, "rx.txt")]
    cond = load(dump, "cond.txt")
    # cond cols: idx fifo_l fifo_r dc_l dc_r dc_en dc_shift est_l est_r
    #            slip xf_en log2 cond_l cond_r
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

    R = []
    R.append(compare("rx stimulus->receiver", stim, rx))
    if cfg.get("drift"):
        R.append(compare_fifo_drift(rx, fifo_out))
    else:
        R.append(compare("fifo rx->fifo_out", rx, fifo_out))

    # dc_block: seed estimator from first dump row, exact sequential
    dc = DcBlock(en=bool(cond[0][5]), shift=cond[0][6])
    dc.dc_l, dc.dc_r = cond[0][7], cond[0][8]
    exp = [dc.push(l, r) for l, r in fifo_out]
    R.append(compare("dc_block fifo->dc_out", exp, dc_out, range(0, 1)))

    xf = SlipXfade()
    exp = [xf.push(r[3], r[4], slip=bool(r[9]), en=bool(r[10]),
                   log2_len=r[11]) for r in cond]
    R.append(compare("slip_xfade dc->cond_out", exp, cond_out, range(0, 1)))

    R.append(compare("cond->fir_trigger_in", cond_out, trig_in))
    if cfg["isinc"]:
        pre = Precomp(os4=cfg["os4"], en=True)
        exp = [pre.push(l, r) for l, r in trig_in]
        R.append(compare("precomp cond->z", exp, z_out))
        fir_src, fir_src_name = z_out, "z"
    else:
        fir_src, fir_src_name = trig_in, "cond(bypass)"

    fir1 = HalfBand127()
    exp1 = []
    for l, r in fir_src:
        ph0, ph1 = fir1.push(l, r)
        exp1 += [ph0, ph1]
    if cfg["os4"]:
        fir1_rows = load(dump, "fir1.txt")
        fir1_act = [(r[2], r[3]) for r in fir1_rows]
        # Probe at stage2 trigger edge captures os_*_data pre-edge, which
        # is already stream order (ph0, ph1) as captured by stage 2.
        R.append(compare(f"halfband127 {fir_src_name}->fir1_out",
                         exp1, fir1_act))
        fir2 = HalfBand23()
        exp2 = []
        for l, r in fir1_act:
            a0l, a0r, a1l, a1r = fir2.push(l, r)
            exp2 += [(a0l, a0r), (a1l, a1r)]
        R.append(compare("halfband23 fir1->dsp_in", exp2, dsp_in))
    else:
        R.append(compare(f"halfband127 {fir_src_name}->dsp_in",
                         exp1, dsp_in))

    comp = Compensation(**COMP_KW) if cfg["comp"] else Compensation()
    exp = [comp.push(l, r) for l, r in dsp_in]
    R.append(compare("compensation dsp_in->xc", exp, xc))

    # quantizer: seed LFSR/err/prev_rpdf from first dump row, cycle deltas
    q = Quantizer()
    first = dsp[0]
    q.set_lfsr_state(first[9], first[10], first[11], first[12])
    q.err_l, q.err_r = first[7], first[8]
    q.err2_l, q.err2_r = first[13], first[14]
    q.prev_rpdf_l, q.prev_rpdf_r = first[15], first[16]
    exp_out, exp_state = [], []
    prev_cycle = first[1]
    for row in dsp:
        q.advance(row[1] - prev_cycle)
        prev_cycle = row[1]
        exp_state.append((q.dither(), (q.err_l, q.err_r), q.lfsr_state()))
        exp_out.append(q.push(row[17], row[18]))
    act_state = [((r[5], r[6]), (r[7], r[8]), (r[9], r[10], r[11], r[12]))
                 for r in dsp]
    state_ok = exp_state == act_state
    print(f"[quantizer-state] {'PASS' if state_ok else 'FAIL'}: "
          f"compared={len(act_state)} (dither/err/LFSR per update)")
    R.append(dict(stage="quantizer-state", ok=state_ok,
                  compared=len(act_state), lag=0,
                  mismatches=0 if state_ok else -1))
    R.append(compare("quantizer xc->dsp_out", exp_out, dsp_out, range(0, 1)))
    R.append(compare("tx dsp_out->serial", dsp_out, tx))
    return R


def main():
    modes = sys.argv[1:] or list(MODES) + ["dsp_unit"]
    summary = {}
    all_ok = True
    for mode in modes:
        print(f"=== {mode} ===")
        R = run_dsp_unit() if mode == "dsp_unit" else run_mode(mode, MODES[mode])
        summary[mode] = R
        all_ok &= all(r["ok"] for r in R)
    (HERE / "dumps" / "summary.json").write_text(
        json.dumps(summary, indent=1))
    print(f"[SOFTMODEL] {'PASS: all stages bit-true' if all_ok else 'FAIL'}")
    return 0 if all_ok else 1


if __name__ == "__main__":
    sys.exit(main())
