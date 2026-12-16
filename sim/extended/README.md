# Extended tests (A127)

Heavier randomized tests beyond `make sim_all`. Toolchain: extracted
fpga-apt by default (`~/workspace/tools/fpga-apt/usr`), override with
`FPGA_APT=/path/to/usr`. Outputs land in `build/extended/` (gitignored).
These are long-running; they are not part of `sim_all`/CI.

| Script | What | Scale |
|---|---|---|
| `sweep.py [N]` | Random-config bit-true sweep: format I2S/LJ, OS/NOS, INVERSE_SINC, FIFO_PREFILL {0,16,64,128}, RX_WIDTH/SLOT_BITS, MCK ratio 128/256/512Fs, input ppm offset (±200 / ±2000 / up to ±12000), BCK phase; stage compare with drift-tolerant FIFO stage + async-FIFO unit random per seed | 120 seeds (1001–1120), deterministic config generation (master seed 20261216), each seed/config recorded in `build/extended/sweep_results.json` |
| `fir_ext.py` | FIR RTL vs exact-integer golden, mixed distributions (uniform/gaussian/extremes/sine+noise/DC/Nyquist/square/silence+impulse/saturation-directed/LSB), INVERSE_SINC subset, directed extremes, 200 random coherent tones image measurement (model) | 250k frames = 1M samples + 50k IS + 1.5k extremes |
| `run_boundary_soak.py` | `boundary_tb.sv`: random rate segments (0.5×/0.91×/1.11×/2×/ppm), clock stops (100–9000 MCK, mute check), mid-stream resets (1–200 MCK); seq monotonicity, fill bounds, LE width, X checks. Variants OS / FIFO_PREFILL=128 / NOS. `soak_tb.sv`: 60k output frames at ±ppm with wobble | 24 boundary seeds (2001–2024) + 2 soaks (3001 +50 ppm, 3002 −80 ppm) |
| `mutation_ext.py` | Original 4 mutations + 10 A127-specific (MAC burst length, history read/write addressing, phase1 delay/latch, bypass, wr_ptr stride, frame-trigger edge detect, saturation shift, coefficient sign) | 14 mutations, files restored byte-for-byte (hash-checked) |

Known harness limits:
- LJ path of `stage_dump_tb.sv` is 24-bit/32-slot only, so LJ sweep
  configs use RX_WIDTH=24/SLOT_BITS=32.
- FIFO_PREFILL > 128 exceeds `compare.py` lag-search range, so the
  sweep caps prefill at 128.
- I2S RX_WIDTH=24 with SLOT_BITS=24 is not a legal combination
  (receiver sample window ends past slot end; frame never completes),
  so it is excluded.
