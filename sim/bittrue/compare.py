#!/usr/bin/env python3
"""Compare RTL stage dumps against the bit-true software model, stage by stage.

Stage isolation: each model is fed the *actual RTL dump* of its input stage,
so a mismatch localizes the fault to that stage:
  rx      stimulus            -> receiver output
  fifo    rx dump             -> FIR input (nominal: pass-through, no
                                 repeat/drop; drift shows up here)
  fir     fir_in dump         -> FirModel -> dsp_in dump (phase0/phase1)
  dsp     dsp_in dump         -> DspModel -> dsp_out dump, plus LFSR state,
                                 dither and error-feedback state per update
  tx      dsp_out dump        -> PCM56 serial decoded output
Sequences are aligned by lag search (startup offsets), then compared exact.
Exit code is nonzero if any stage mismatches.
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from model import DspModel, FirModel, Fir2Model, SlipXfadeModel, Os4CascadeModel  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
DUMP = ROOT / "build" / "bittrue"
MODE = "os"  # or "nos": FIR bypassed, dsp_in must equal fir_in sequence
DRIFT = False  # input/output rate mismatch: fifo stage allows repeat/drop
INVERSE_SINC = False
HEADROOM = False
RX_WIDTH = 24


def load(name, skip_header=False):
    rows = []
    for line in (DUMP / name).read_text().splitlines():
        if skip_header:
            skip_header = False
            continue
        rows.append([int(v) for v in line.split()])
    return rows


def compare(name, expected, actual, lag_range=range(-4, 301)):
    """expected/actual: lists of tuples. Find lag (actual[i] vs expected[i-lag])
    minimizing mismatches; report exact-match verdict."""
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
    _, lag, pairs, mism = best
    maxdiff = max((abs(e[c] - a[c]) for e, a in pairs for c in range(len(e))),
                  default=0)
    ok = not mism
    print(f"[{name}] {'PASS' if ok else 'FAIL'}: compared={len(pairs)} "
          f"lag={lag} mismatches={len(mism)} max_abs_diff={maxdiff}")
    for i, e, a in mism[:5]:
        print(f"    first mismatch at compared[{i}]: expected={e} actual={a}")
        for j in range(max(0, i - 2), min(len(pairs), i + 3)):
            mark = ">>" if j == i else "  "
            print(f"    {mark} [{j}] expected={pairs[j][0]} actual={pairs[j][1]}")
    return ok


def compare_fifo_drift(rx, fir_in):
    """Under rate drift the FIFO output must be the rx sequence with only
    repeats (slow input) and/or drops (fast input): a monotone subsequence
    with repetitions. Greedy alignment; identical consecutive stimulus
    frames make repeat/drop attribution ambiguous, so this verifies
    sequence integrity, not exact event positions."""
    # Start after startup zeros: align on first fir_in frame that appears
    # in rx at/after some offset, then walk both sequences.
    best = None
    for start in range(0, 40):
        i, repeats, drops, bad = start, 0, 0, 0
        prev = None
        for frame in fir_in:
            if prev is not None and frame == prev and (i >= len(rx) or rx[i] != frame):
                repeats += 1
                continue
            while i < len(rx) and rx[i] != frame:
                drops += 1
                i += 1
            if i >= len(rx):
                bad += 1
            else:
                i += 1
            prev = frame
        score = (bad, repeats + drops)
        if best is None or score < best[0]:
            best = (score, start, repeats, drops, bad)
    _, start, repeats, drops, bad = best
    ok = bad == 0
    print(f"[fifo rx->fir_in drift] {'PASS' if ok else 'FAIL'}: "
          f"fir_in={len(fir_in)} start_offset={start} repeats={repeats} "
          f"drops={drops} unmatched={bad}")
    return ok


def main():
    shift = 24 - RX_WIDTH
    stim = [((r[1] >> shift) << shift, (r[2] >> shift) << shift)
            for r in load("stimulus.csv", skip_header=True)]
    rx = [(r[1], r[2]) for r in load("rx.txt")]
    fir_in = [(r[1], r[2]) for r in load("fir_in.txt")]
    dsp_rows = load("dsp_in.txt")
    dsp_in = [(r[3], r[4]) for r in dsp_rows]
    dsp_out = [(r[1], r[2]) for r in load("dsp_out.txt")]
    tx = [(r[1], r[2]) for r in load("tx.txt")]

    results = []
    results.append(compare("rx  stimulus->receiver", stim, rx))
    # Conditioning stage (slip_xfade, registered output): exact sequential
    # model compare; its output is the true FIR/NOS input.
    cond_rows = load("cond.txt") if (DUMP / "cond.txt").exists() else []
    if cond_rows:
        cond_in = [(r[1], r[2]) for r in cond_rows]
        cond_out = [(r[6], r[7]) for r in cond_rows]
        if DRIFT:
            results.append(compare_fifo_drift(rx, cond_in))
        else:
            results.append(compare("fifo rx->cond_in", rx, cond_in))
        xf = SlipXfadeModel()
        xf_expected = [xf.push(r[1], r[2], slip=bool(r[3]),
                               en=bool(r[4]), log2_len=r[5])
                       for r in cond_rows]
        results.append(compare("cond slip_xfade exact", xf_expected,
                               cond_out, lag_range=range(0, 1)))
        fir_src = cond_out
    else:
        if DRIFT:
            results.append(compare_fifo_drift(rx, fir_in))
        else:
            results.append(compare("fifo rx->fir_in", rx, fir_in))
        fir_src = fir_in

    if MODE == "nos":
        results.append(compare("fir bypass cond->dsp_in", fir_src, dsp_in))
    elif MODE == "os4":
        cascade = Os4CascadeModel(inverse_sinc=INVERSE_SINC, headroom=HEADROOM)
        os4_expected = []
        for left, right in fir_src:
            os4_expected += cascade.push(left, right)
        results.append(compare("cascade fir_in->os4_out", os4_expected, dsp_in))
    else:
        fir = FirModel(inverse_sinc=INVERSE_SINC, headroom=HEADROOM)
        fir_expected = []
        for left, right in fir_src:
            phase0, phase1 = fir.push(left, right)
            fir_expected += [phase0, phase1]
        results.append(compare("fir fir_in->dsp_in", fir_expected, dsp_in))

    # DSP: seed LFSR + error state from the first dump row, then predict
    # every following row using the recorded MCK cycle deltas.
    dsp = DspModel()
    first = dsp_rows[0]
    dsp.set_lfsr_state(first[9], first[10], first[11], first[12])
    dsp.err_l, dsp.err_r = first[7], first[8]
    dsp.err2_l, dsp.err2_r = first[13], first[14]
    dsp.prev_rpdf_l, dsp.prev_rpdf_r = first[15], first[16]
    exp_out, exp_state = [], []
    prev_cycle = first[1]
    for row in dsp_rows:
        dsp.advance(row[1] - prev_cycle)
        prev_cycle = row[1]
        exp_state.append((dsp.dither(), (dsp.err_l, dsp.err_r), dsp.lfsr_state()))
        exp_out.append(dsp.push(row[3], row[4]))
    act_state = [((r[5], r[6]), (r[7], r[8]), (r[9], r[10], r[11], r[12]))
                 for r in dsp_rows]
    state_ok = exp_state == act_state
    print(f"[dsp-state] {'PASS' if state_ok else 'FAIL'}: "
          f"compared={len(act_state)} (dither/err/LFSR per update)")
    if not state_ok:
        for i, (e, a) in enumerate(zip(exp_state, act_state)):
            if e != a:
                print(f"    first mismatch at dsp_in[{i}]: expected={e} actual={a}")
                break
    results.append(state_ok)
    results.append(compare("dsp dsp_in->dsp_out", exp_out, dsp_out,
                           lag_range=range(0, 1)))
    results.append(compare("tx  dsp_out->serial", dsp_out, tx))

    ok = all(results)
    print(f"[BITTRUE] {'PASS: all stages bit-true' if ok else 'FAIL: see stages above'}")
    return 0 if ok else 1


if __name__ == "__main__":
    import argparse
    ap = argparse.ArgumentParser()
    ap.add_argument("--dir", default=str(DUMP), help="dump directory")
    ap.add_argument("--mode", choices=("os", "nos", "os4"), default="os")
    ap.add_argument("--inverse-sinc", action="store_true")
    ap.add_argument("--headroom", action=argparse.BooleanOptionalAction, default=True)
    ap.add_argument("--rx-width", type=int, default=24)
    ap.add_argument("--drift", action="store_true",
                    help="allow FIFO repeat/drop in fifo stage")
    args = ap.parse_args()
    DUMP = Path(args.dir)
    MODE = args.mode
    DRIFT = args.drift
    INVERSE_SINC = args.inverse_sinc
    HEADROOM = args.headroom
    RX_WIDTH = args.rx_width
    sys.exit(main())
