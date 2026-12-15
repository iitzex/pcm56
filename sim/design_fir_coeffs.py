#!/usr/bin/env python3
"""Design the 47-tap half-band 2x interpolation FIR coefficients.

Method: weighted least squares with half-band constraints (center tap = 1 in
interpolation scaling, even-offset taps = 0), passband 0..0.45*Fs_in,
stopband 0.55*Fs_in..Fs_in (image band), quantized to Q1.23.
Prints the SystemVerilog coefficient tables used in rtl/oversampler_fir.sv
and the quantized frequency response. Run after any coefficient change and
paste/compare against the RTL; sim/analyze_fir_response.py verifies the RTL
values independently.
"""
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
from analyze_fir_response import halfband_ls, report  # noqa: E402


def sv_case(name, coeffs):
    lines = [f"    function automatic logic signed [24:0] {name};",
             "        input logic [4:0] idx;",
             "        case (idx)"]
    for i, c in enumerate(coeffs):
        expr = f"25'sd{c}" if c >= 0 else f"25'sd0 - 25'sd{-c}"
        lines.append(f"            5'd{i}: {name} = {expr};")
    lines += [f"            default: {name} = 25'sd0;",
              "        endcase",
              "    endfunction"]
    return "\n".join(lines)


def main():
    h = halfband_ls(47)
    q = np.round(h * 2**23).astype(int)
    report(q / 2**23, "47-tap half-band, Q1.23 quantized")
    print()
    print(sv_case("coeff_p0", q[0::2].tolist()))
    print()
    print(sv_case("coeff_p1", q[1::2].tolist()))


if __name__ == "__main__":
    main()
