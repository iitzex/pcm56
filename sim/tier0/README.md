# Tier-0 FIFO verification (2026-12-22)

Ho request: heavy random test, 100% coverage target, boundary thinking,
Python DSP bit-to-bit for the Tier-0 FIFO change (4096 depth, prefill
half, single-slip drop@3/4 / repeat@1/4 with cooldown, bulk recenter,
slip_xfade log2=2 default-on registered output, jitter slip counter).

- `model_random.py` — FifoControlModel + SlipXfadeModel (sim/bittrue/
  model.py) directed boundary checks + 520-seed random (~1.5M frames):
  ppm {0,+-2,+-5,+-20,+-100,+-1000}+random, drift steps, clock loss,
  long silence, gross burst/stall. `make sim_tier0_model`
- `xfade_unit_tb.sv` + `check_xfade_dump.py` — slip_xfade +
  jitter_monitor unit bit-true vs SlipXfadeModel, 150k updates/seed.
  `make sim_tier0_xfade`
- `random_top_tb.sv` + `run_rtl_random.py` — Verilator top-level random
  sweep, 19 configs (I2S/LJ, OS1/2/4, RX 16/20/24, slot 24/32, FIFO
  AW 6/7/8/12, prefill legacy/centered/near-watermark, xfade 0/2/4,
  MCK 128/256/512Fs) x seeds, exact-ppm + accelerated drift ratios,
  silence/clock-loss/mid-reset events, seq integrity + recovery checks.
  Summary: build/tier0/rtl_random_summary.json. `make sim_tier0_random`
- Stage bit-true: sim/bittrue/stage_dump_tb.sv now dumps cond.txt
  (dc/xfade in, slip, en, log2, registered out) and compare.py checks
  SlipXfadeModel exact per frame; xfade default log2=2 in the TB
  (override -DBT_XFADE_LOG2=n).
- `coverage/` — supplemental Verilator coverage harness (coverage only,
  no assertions): parameterizations no existing TB instantiates
  (ENABLE_FIFO=0, off-center prefill, xfade clamp, jitter fill fall).
  With these, changed-RTL line+branch coverage points reach 100%
  (i2s_top 52/52 line, 46/46 branch; slip_xfade 14/14, 6/6;
  jitter_monitor 8/8, 18/18). Denominator = elaborated lines with
  coverage points only; SYNTHESIS ODDR/DCCA and elaboration guards are
  outside it. See final report for the honest boundary.
