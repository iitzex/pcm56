# Hardware-in-the-loop stage capture (ecp5-JTAGG ILA)

Captures internal PCM56 stage values on the board with the sibling
[ecp5-JTAGG](../../../ecp5-JTAGG) BRAM ILA and compares them against the
bit-true software model (`sim/bittrue/model.py`).

## Pieces

- `pcm56_ila_top.sv` — wrapper: `i2s_top` (with `dbg_*` taps) +
  `ecp5_jtagg_ila` (4 probe channels + ILA status/data/status2).
  `CAPTURE_SRC` selects the 32-bit ILA sample:
  - `0`: `{dsp_left[15:0], dsp_right[15:0]}`, strobe on dsp_update
  - `1`: `{stage_left[23:0], fifo_fill[7:0]}`, strobe on frame_done
  - `2`: `{dsp_in_left[23:0], flags}`, strobe on dsp_update
  - `3`: jitter monitor `{period_mck_cycles, fifo_fill, mute, valid}`,
    strobe per input frame; analyze with `analyze_jitter.py`
    (rate offset ppm, period distribution, fill trend/time-to-slip)
- `pcm56_ila_tb.sv` — full-chain simulation: I2S stimulus in, ILA capture,
  JTAGG ER1/ER2 readout via the ecp5-JTAGG TAP model, writes
  `build/hil/capture.csv` in `ila_read.py` format.
- `ila_capture_to_stage.py` — decode capture CSV to stage txt and compare
  against FirModel+DspModel fed a stimulus (lag search, ±2 LSB16 tolerance
  because on-board dither phase is not predictable from power-up).

## Run (simulation)

```sh
make sim_hil     # capture chain sim + model comparison
make synth_hil   # synthesize wrapper top (JTAGG primitive included)
```

## Run (board)

1. Build/flash `pcm56_ila_top` (P&R with `pinmap.lpf`; JTAGG needs no pins).
   Arm/trigger are internal: auto-arm after reset release, auto-trigger
   after `AUTO_TRIGGER_SAMPLES` samples (default 384, filling the
   512-deep capture pre-trigger region). No ila_* board pins at all;
   frozen state is read over JTAGG.
2. Feed the known stimulus from the I2S source.
3. Read the capture over dirtyJTAG:

   ```sh
   ../ecp5-JTAGG/host/ila_read.py --channels 4 --out cap.csv
   python3 sim/hil/ila_capture_to_stage.py cap.csv --src 0 \
       --stimulus build/bittrue/stimulus.csv
   ```

## Status / limits

- Simulation-verified end to end (capture_len=64 in TB, model comparison
  PASS, max diff 2 LSB16). Wrapper synthesizes and place-and-routes:
  1654 LUT4, 4 DP16KD (FIFO 3 + ILA 1), 1 JTAGG, timing PASS.
- **Not yet hardware-validated**: ecp5-JTAGG itself is still pending
  dirtyJTAG on-board validation, so first board use must validate the
  JTAGG readout (probe channels, status magic) before trusting captures.
- One 32-bit sample per strobe; capture depth 512 by default
  (`ILA_DEPTH`), trigger via `AUTO_TRIGGER_SAMPLES` (default 384).
