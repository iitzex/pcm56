#!/usr/bin/env python3
"""Extended mutation test: original 4 points + A127-specific points
(MCK burst schedule, history-64 addressing, bypass, phase1 delay/latch,
saturation shift, coefficient sign). Each mutation is applied in place,
the relevant test must FAIL, then the file is restored byte-for-byte
(hash-verified)."""
import hashlib, json, os, subprocess, sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
EXT = ROOT / "build/extended"
T = Path(os.environ.get("FPGA_APT", Path.home() / "workspace/tools/fpga-apt/usr"))
MAKE_ARGS = [f"IVERILOG={T}/bin/iverilog -B{T}/lib/x86_64-linux-gnu/ivl",
             f"VVP={T}/bin/vvp"]

MUTATIONS = [
    ("FIR coefficient typo", "rtl/oversampler_fir.sv",
     "25'sd5334517", "25'sd5334518", ["make", "sim_coeff"]),
    ("DSP truncation off by one", "rtl/audio_dsp.sv",
     "sat_l[IN_WIDTH-1 : TRUNC_BITS]", "sat_l[IN_WIDTH-1 : TRUNC_BITS-1]",
     ["make", "sim_bittrue"]),
    ("LE window shortened", "rtl/pcm56_transmitter.sv",
     "(bit_cnt_i <  6'd1  + WIDTH[5:0])",
     "(bit_cnt_i <  6'd1  + WIDTH[5:0] - 6'd1)", ["make", "sim_bittrue"]),
    ("FIFO drop target wrong", "rtl/i2s_top.sv",
     "FIFO_DROP_TARGET = 11'd512", "FIFO_DROP_TARGET = 11'd100",
     ["make", "sim_drift"]),
    ("A127 MAC burst truncated (64->63 taps)", "rtl/oversampler_fir.sv",
     "PHASE0_TAPS = 7'd64", "PHASE0_TAPS = 7'd63", ["make", "sim_fir"]),
    ("A127 history read addr off by one", "rtl/oversampler_fir.sv",
     "rd_addr = wr_ptr - mac_step_lo - 6'd1;",
     "rd_addr = wr_ptr - mac_step_lo - 6'd2;", ["make", "sim_fir"]),
    ("A127 phase1 delay 31->30", "rtl/oversampler_fir.sv",
     "rd_addr = wr_ptr - 6'd31;", "rd_addr = wr_ptr - 6'd30;",
     ["make", "sim_fir"]),
    ("A127 newest-sample bypass dropped", "rtl/oversampler_fir.sv",
     "accum_l  <= bypass_prod_l;", "accum_l  <= 56'd0;", ["make", "sim_fir"]),
    ("A127 wr_ptr stride +2", "rtl/oversampler_fir.sv",
     "wr_ptr   <= wr_ptr + 6'd1;", "wr_ptr   <= wr_ptr + 6'd2;",
     ["make", "sim_fir"]),
    ("A127 frame_trigger edge-detect removed", "rtl/oversampler_fir.sv",
     "wire  frame_trigger = clk_en_i && frame_done_i && !frame_done_d;",
     "wire  frame_trigger = clk_en_i && frame_done_i;", ["make", "sim_fir"]),
    ("A127 sat_trunc shift off by one", "rtl/oversampler_fir.sv",
     "shifted = val[55:23];", "shifted = val[54:22];", ["make", "sim_fir"]),
    # NB: latch at bit_cnt 1 instead of 0 is an equivalent mutant (DSP
    # samples phase1 at the end of bit_cnt 1, output still settled), so
    # mutate to bit_cnt 2, past the DSP sample point.
    ("A127 phase1 latch bit_cnt 0->2", "rtl/oversampler_fir.sv",
     "if (bit_cnt_i == 6'd0 && bit_cnt_d != 6'd0) begin",
     "if (bit_cnt_i == 6'd2 && bit_cnt_d != 6'd2) begin",
     ["make", "sim_bittrue"]),
    ("A127 coeff sign flip (tap31)", "rtl/oversampler_fir.sv",
     "6'd31: coeff_p0 = 25'sd5334517;",
     "6'd31: coeff_p0 = 25'sd0 - 25'sd5334517;", ["make", "sim_coeff"]),
    ("A127 history write addr off by one", "rtl/oversampler_fir.sv",
     "hist_mem_l[wr_ptr + 6'd1] <= left_data_i;",
     "hist_mem_l[wr_ptr + 6'd2] <= left_data_i;", ["make", "sim_fir"]),
]

def main():
    only = sys.argv[1:] or None
    results = []
    for name, rel, old, new, cmd in MUTATIONS:
        if only and not any(o in name for o in only):
            continue
        path = ROOT / rel
        original = path.read_bytes()
        h0 = hashlib.sha256(original).hexdigest()
        text = original.decode()
        if old not in text:
            print(f"[MUT] SKIP {name}: pattern not found", flush=True)
            results.append(dict(name=name, caught=False, skip=True))
            continue
        try:
            path.write_text(text.replace(old, new, 1))
            p = subprocess.run(cmd + MAKE_ARGS, cwd=ROOT,
                               capture_output=True, text=True, timeout=900)
            caught = p.returncode != 0
            print(f"[MUT] {'PASS' if caught else 'FAIL'}: {name} "
                  f"({'caught' if caught else 'NOT caught'} by "
                  f"{' '.join(cmd)})", flush=True)
            for line in (p.stdout + p.stderr).strip().splitlines()[-3:]:
                print(f"      {line}", flush=True)
            results.append(dict(name=name, caught=caught, cmd=" ".join(cmd)))
        finally:
            path.write_bytes(original)
            assert hashlib.sha256(path.read_bytes()).hexdigest() == h0
    EXT.mkdir(parents=True, exist_ok=True)
    (EXT/"mutation_results.json").write_text(json.dumps(results, indent=1))
    n = sum(r["caught"] for r in results)
    print(f"[MUT] {n}/{len(results)} caught")
    return 0 if n == len(results) else 1

if __name__ == "__main__":
    sys.exit(main())
