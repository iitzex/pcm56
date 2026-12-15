# Bit-true stage comparison environment

Software model of each PCM56 pipeline stage, compared sample-by-sample
(exact integer equality) against values probed from RTL simulation.

## Run

```sh
make sim_bittrue          # I2S + OS (default)
make sim_bittrue_nos      # I2S + NOS (FIR bypass)
make sim_bittrue_lj       # Left-Justified + OS
make sim_bittrue_lj_nos   # Left-Justified + NOS
make sim_bittrue_512      # MCK 512Fs (MCK_PER_BCK=8)
make sim_bittrue_128      # MCK 128Fs (MCK_PER_BCK=2)
make sim_bittrue_phase    # async BCK phase offset vs MCK
make sim_bittrue_drift_slow  # input Fs 0.909x output (FIFO repeats)
make sim_bittrue_drift_fast  # input Fs 1.111x output (FIFO fills)
make sim_hil              # ecp5-JTAGG ILA capture chain (see sim/hil/)
make sim_coeff            # RTL constants vs design/model constants drift check
make sim_all              # includes all of the above
```

With the extracted toolchain in this workspace:

```sh
T=$HOME/workspace/tools/fpga-apt/usr
make sim_bittrue IVERILOG="$T/bin/iverilog -B$T/lib/x86_64-linux-gnu/ivl" VVP="$T/bin/vvp"
```

Exit code is nonzero if any stage mismatches; the report names the stage,
the alignment lag, mismatch count, max abs diff, and the first mismatching
sample (expected vs actual).

## Stages compared

| Stage | RTL source | Software model | Dump file |
|---|---|---|---|
| rx | `i2s_receiver` output per frame | stimulus itself | `build/bittrue/rx.txt` |
| fifo | sample shifted into FIR history | rx dump (nominal pass-through; repeat/drop under drift shows here) | `fir_in.txt` |
| fir | FIR phase0/phase1 output at each `dsp_update` | `FirModel` fed the fir_in dump | `dsp_in.txt` |
| dsp-state | dither, error-feedback state, 4 LFSR states per update | `DspModel` seeded from first dump row, advanced by recorded MCK cycle deltas | `dsp_in.txt` |
| dsp | 16-bit DSP output | `DspModel` fed the dsp_in dump | `dsp_out.txt` |
| tx | PCM56 serial (SDO/LE/BCK) decoded | dsp_out dump | `tx.txt` |

Stage isolation is the point: each model is fed the *actual RTL dump* of
its input stage, so a mismatch localizes the fault to that one stage
instead of everything downstream.

## Files

- `model.py` — `FirModel` (coefficients parsed from RTL, exact MAC/shift/
  saturation) and `DspModel` (Galois LFSRs, TPDF dither, error feedback,
  saturation, truncation). Importable for ad-hoc analysis:

  ```python
  from model import FirModel, DspModel
  fir = FirModel()
  phase0, phase1 = fir.push(left24, right24)
  ```

- `gen_stimulus.py` — stimulus segments: zero, L/R impulses, DC full
  scale both polarities, LSB-level, full-range independent random, sine
  with independent L/R phase, flush. Edit `build()` to add cases.
- `stage_dump_tb.sv` — drives I2S into `i2s_top` (FIFO + OS) and probes
  each stage, including DSP internal state. Probing starts after the
  final reset release.
- `compare.py` — lag-search alignment + exact comparison per stage.

## Notes / limits

- The DSP LFSRs free-run at MCK, so dither is cycle-dependent. The model
  is seeded from the first probed state and advanced by the recorded
  cycle deltas; this verifies LFSR stepping, dither extraction, error
  feedback and quantization exactly, but does not predict the absolute
  dither phase from power-up (that depends on reset-release timing).
- FIFO is checked as a sequence, not a cycle-accurate async model. At
  nominal rate it must pass through exact; under input drift
  (`--drift`) it must be the rx sequence with only repeats/drops, while
  every downstream stage stays bit-true exact. Recentering behavior has
  its own test (`make sim_drift`).
- Clock sweep: MCK 128/256/512Fs (timing_gen MCK_PER_BCK parameter),
  async BCK phase, and ±~10% input rate drift are covered. Input BCK is
  assumed 64Fs slots; 32Fs-slot sources are not supported by the receiver.
- All four format/mode combinations (I2S/LJ x OS/NOS) are covered.
  The LJ+OS run found a real bug on first use: LE pulsed only once per
  frame (phase-1 sample never latched); fixed in pcm56_transmitter.sv.
- Stage dumps are X/Z-checked in the TB; any X in a dumped value fails
  the run.
