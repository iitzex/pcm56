#!/usr/bin/env python3
"""Design the 127-tap half-band 2x interpolation FIR coefficients.

Method: weighted least squares with half-band constraints (center tap = 1 in
interpolation scaling, even-offset taps = 0), passband 0..20 kHz and
stopband 24.1 kHz..Fs_in at 44.1 kHz in (image band), quantized to Q1.23.
Prints the SystemVerilog coefficient tables used in rtl/oversampler_fir.sv
and the quantized frequency response. Run after any coefficient change and
paste/compare against the RTL; sim/analyze_fir_response.py verifies the RTL
values independently.
"""
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
from analyze_fir_response import halfband_ls, precomp_ls, report  # noqa: E402


def sv_case(name, coeffs):
    lines = [f"    function automatic logic signed [24:0] {name};",
             "        input logic [5:0] idx;",
             "        case (idx)"]
    for i, c in enumerate(coeffs):
        expr = f"25'sd{c}" if c >= 0 else f"25'sd0 - 25'sd{-c}"
        lines.append(f"            6'd{i}: {name} = {expr};")
    lines += [f"            default: {name} = 25'sd0;",
              "        endcase",
              "    endfunction"]
    return "\n".join(lines)


def main():
    h = halfband_ls(127)
    q = np.round(h * 2**23).astype(int)
    report(q / 2**23, "127-tap half-band, Q1.23 quantized")
    print()
    print(sv_case("coeff_p0", q[0::2].tolist()))
    print()
    print(sv_case("coeff_p1", q[1::2].tolist()))
    print()
    # Inverse-sinc compensation: 15-tap input-rate pre-compensator, one set
    # per latch ratio (see precomp_ls docstring / check_inverse_sinc.py).
    for latch in (2, 4):
        q_pre = np.round(precomp_ls(15, latch) * 2**23).astype(int)
        print(f"precomp OS{latch} (15-tap, Q1.23): {q_pre.tolist()}")


if __name__ == "__main__":
    main()
