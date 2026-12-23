# Hardware-in-the-loop stage capture (ecp5-JTAGG ILA)

Captures internal PCM56 stage values on the board with the sibling
[ecp5-JTAGG](../../../ecp5/ecp5-JTAGG) BRAM ILA and compares them against the
bit-true software model (`sim/bittrue/model.py`). Also supports runtime writes
to `calib_regs` over JTAGG ER2 without extra board pins.

## Pieces

- `pcm56_ila_top.sv` — wrapper: `i2s_top` (with `dbg_*` taps and
  `CALIB_WR_PORTS`) + `ecp5_jtagg_ila` (5 probe channels + ILA status/data/status2)
  + `rtl/jtagg_calib_loader.sv`. `CAPTURE_SRC` selects the 32-bit ILA sample:
  - `0`: `{dsp_left[15:0], dsp_right[15:0]}`, strobe on dsp_update
  - `1`: `{stage_left[23:0], fifo_fill[7:0]}`, strobe on frame_done
  - `2`: `{dsp_in_left[23:0], flags}`, strobe on dsp_update
  - `3`: jitter monitor `{period_mck_cycles, fifo_fill, mute, valid}`,
    strobe per input frame; analyze with `analyze_jitter.py`
    (rate offset ppm, period distribution, fill trend/time-to-slip)
  - probe ch4 echoes `{8'hC5, calib_regs.rdata_o}` for the last written address
- `pcm56_ila_tb.sv` — full-chain simulation: I2S stimulus in, ILA capture,
  JTAGG ER1/ER2 readout and calibration write path via the ecp5-JTAGG TAP
  model, writes `build/hil/capture.csv` in `ila_read.py` format.
- `jtagg_calib_loader_tb.sv` — unit test for the ER2 image decoder (arbitrary
  7-bit chunk values, idle ignore, partial image, single-cycle we).
- `calib_write.py` — host CLI for runtime calibration writes over ER2.
- `ila_capture_to_stage.py` — decode capture CSV to stage txt and compare
  against FirModel+DspModel fed a stimulus (lag search, ±2 LSB16 tolerance
  because on-board dither phase is not predictable from power-up).

## Runtime calibration writes (ER2)

ecp5-JTAGG ER1 is read-only, so host→FPGA writes use the 7-bit ER2 payload
exported by `ecp5_jtagg_ila`. One image is exactly 5 committed ER2 writes:

```
0x60                      START (idle state only; resets chunk state)
4 x 7-bit LSB-first       chunks of word = {addr[3:0], data[23:0]}
                          (word[7*k +: 7], k=0..3; any 7-bit value is data)
```

The 4th chunk commits a one-cycle write to `calib_regs`. Transport integrity
is checked by ER2 readback, not by chunk values, so the host must not
interleave other ER2 writes (channel selects, ILA control `0x70..0x77`,
auto-rotate `0x7F`) inside an image. ER1 probe ch4 reads
`{8'hC5, payload[23:0]}` for verification. Consecutive ER2 commits must be
spaced by ≥ 4 `dbg_mck_buf` cycles (≥ 160 ns at 25 MHz); `calib_write.py`
satisfies this via TAP/idle pacing.

HIL builds (`-DCALIB_WR_PORTS`) freeze gain regs 3–6 and addr 9's `ns_coeff`
to elaboration constants to fit the LFE5U-25F's 28 MULT18X18D (24/28 used);
all other registers, including `dither_scale` in addr 9, remain writable.
Plain bitstreams have no extra IO pins (`we_i` tied 0).

## Run (simulation)

```sh
make sim_hil           # capture chain sim + calibration writes + model comparison
make sim_calib_loader  # unit test for the ER2 image decoder
make synth_hil         # synthesize + P&R wrapper top (JTAGG primitive included)
```

## Run (board)

1. Build/flash `pcm56_ila_top` (P&R with `pinmap.lpf`; JTAGG needs no pins).
   Arm/trigger are internal: auto-arm after reset release, auto-trigger
   after `AUTO_TRIGGER_SAMPLES` samples (default 384, filling the
   512-deep capture pre-trigger region). No ila_* board pins at all;
   frozen state is read over JTAGG.
2. Feed the known stimulus from the I2S source; optionally write calibration
   registers first (e.g. `python3 sim/hil/calib_write.py --addr 9 --data 0x1D61B2`,
   then `--read` to inspect probe4).
3. Read the capture over dirtyJTAG:

   ```sh
   ../../ecp5/ecp5-JTAGG/host/ila_read.py --channels 5 --out cap.csv
   python3 sim/hil/ila_capture_to_stage.py cap.csv --src 0 \
       --stimulus build/bittrue/stimulus.csv
   ```

## Status / limits

- Simulation-verified end to end (capture_len=64 in TB, model comparison
  PASS, max diff 2 LSB16; calibration write/echo checks PASS; decoder unit
  test PASS). Wrapper synthesizes and place-and-routes: 24/28 MULT18X18D,
  15/56 DP16KD, 1 JTAGG, timing PASS.
- **Not yet hardware-validated**: ecp5-JTAGG itself is still pending
  dirtyJTAG on-board validation, so first board use must validate the
  JTAGG readout (probe channels, status magic, ER2 write readback) before
  trusting captures or calibration writes.
- One 32-bit sample per strobe; capture depth 512 by default
  (`ILA_DEPTH`), trigger via `AUTO_TRIGGER_SAMPLES` (default 384).
