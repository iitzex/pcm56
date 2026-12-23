#!/usr/bin/env python3
"""Drift check: RTL constants vs software design/model constants.

The bit-true model parses FIR coefficients from the RTL, so a coefficient
typo would be mirrored in the model and go unnoticed. This check compares
the RTL coefficients against the independent design script output, and the
DSP LFSR seeds/polynomials in rtl/audio_dsp.sv against sim/bittrue/model.py.
"""
import re
import sys
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "sim"))
sys.path.insert(0, str(ROOT / "sim" / "bittrue"))
from analyze_fir_response import halfband_ls, precomp_ls             # noqa: E402
from gen_fir_vectors import parse_coeffs, parse_precomp              # noqa: E402
from model import LFSRS                               # noqa: E402


def main():
    ok = True
    p0, p1 = parse_coeffs()
    design = np.round(halfband_ls(127) * 2**23).astype(int)
    exp_p0, exp_p1 = design[0::2].tolist(), design[1::2].tolist()
    pre_os2 = parse_precomp(os4=False)
    pre_os4 = parse_precomp(os4=True)
    exp_pre_os2 = np.round(precomp_ls(15, 2) * 2**23).astype(int).tolist()
    exp_pre_os4 = np.round(precomp_ls(15, 4) * 2**23).astype(int).tolist()
    if (p0 == exp_p0 and p1 == exp_p1 and pre_os2 == exp_pre_os2
            and pre_os4 == exp_pre_os4):
        print("[DRIFT] PASS: RTL FIR coefficients match design (127-tap half-band + 15-tap precomp OS2/OS4)")
    else:
        ok = False
        print("[DRIFT] FAIL: RTL FIR coefficients differ from design output")
        for name, got, exp in (("p0", p0, exp_p0), ("p1", p1, exp_p1),
                               ("pre_os2", pre_os2, exp_pre_os2),
                               ("pre_os4", pre_os4, exp_pre_os4)):
            for i, (g, e) in enumerate(zip(got, exp)):
                if g != e:
                    print(f"    coeff_{name}[{i}]: rtl={g} design={e}")

    dsp = (ROOT / "rtl" / "audio_dsp.sv").read_text()
    for key, reg in (("l1", "lfsr_l1"), ("l2", "lfsr_l2"),
                     ("r1", "lfsr_r1"), ("r2", "lfsr_r2")):
        width, poly, seed = LFSRS[key]
        seed_m = re.search(rf"{reg} = \d*'h([0-9A-Fa-f]+)", dsp)
        poly_m = re.search(rf"{reg}\[.*?\? \d+'h([0-9A-Fa-f]+)", dsp, re.S)
        rtl_seed = int(seed_m.group(1), 16) if seed_m else None
        rtl_poly = int(poly_m.group(1), 16) if poly_m else None
        if rtl_seed == seed and rtl_poly == poly:
            print(f"[DRIFT] PASS: {reg} seed/poly match model.py")
        else:
            ok = False
            print(f"[DRIFT] FAIL: {reg} rtl seed={rtl_seed} poly={rtl_poly} "
                  f"model seed={seed:#x} poly={poly:#x}")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
