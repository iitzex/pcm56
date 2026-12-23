# Software-only improvements (no hardware change)

2026-12-16. Everything here is FPGA RTL / firmware-side only: no extra
chips, no board change. Compensation features default to neutral/off; the one default-on
change is NS2-soft+HPDF (item 8, model-proven SINAD gain at all
levels, idle spur unchanged; reg 12 / NS2_HPDF=0 restores legacy
TPDF+1st-order NS). Bit-true suite mirrors the new default exact. Compensation coefficients are per-chip/per-channel and
must come from measurement; the framework ships with zeros.

## What was implemented

| # | Feature | Where | Default |
|---|---|---|---|
| 1 | Sign-offset + per-half gain predistortion (INL / major-carry step comp) | `rtl/audio_dsp.sv`, regs 1–6 | off, coeff 0 |
| 2 | Zero-crossing glitch pulse compensation | `rtl/audio_dsp.sv`, regs 7–8 | off, coeff 0 |
| 3 | Dither amplitude scale + NS coefficient tuning | `rtl/audio_dsp.sv`, reg 9 | 256/256 = unity |
| 4 | 4x oversampling (A127 + 23-tap stage-2, four 16-BCK windows) | `rtl/oversampler2_fir.sv`, `OS_FACTOR=4` / `make os4` | off (OS2 default) |
| 8 | Soft 2nd-order NS (1.2,-0.3) + HPDF dither | `rtl/audio_dsp.sv`, reg 12 | **on** (+1.0..2.5 dB SINAD model) |
| 5 | FIFO slip crossfade concealment | `rtl/slip_xfade.sv`, reg 10 | **on**, 4 frames (`SLIP_XFADE_LOG2=2`, A/B `sim/slip_xfade_ab.py`) |
| 6 | DC blocker (dynamic-bias alternative that needs no analog subtraction) | `rtl/dc_block.sv`, reg 11 | off |
| 7 | Calibration register file (build-time presets + JTAGG ER2 runtime writes in HIL builds) | `rtl/calib_regs.sv`, `rtl/jtagg_calib_loader.sv`, `sim/hil/calib_write.py` | neutral |

Register map and formats are documented in `rtl/calib_regs.sv`.
Build-time presets: `CALIB_INIT_CTRL`, `CAL_OFF_L_Q8/R`, `CAL_GLITCH_L_Q8/R`,
`SLIP_XFADE_LOG2`, `DC_BLOCK`. Runtime write port is deliberately
not exposed at the plain top (65 IO pins break P&R auto-placement; verified);
in HIL/JTAGG builds `CALIB_WR_PORTS` connects `calib_regs` to
`rtl/jtagg_calib_loader.sv`, which decodes count-framed ER2 writes
(`0x60` start + 4 x 7-bit LSB-first chunks of `{addr[3:0], data[23:0]}`)
and echoes readback on ILA probe ch4 (`{8'hC5, payload[23:0]}`).
See `sim/hil/README.md` for the protocol and host CLI.

## 4x oversampling (integrated 2026-12-16, parameter-gated)

OS4 is wired into `i2s_top`/transmitter behind `OS_FACTOR=4`
(`make os4`); default remains OS2. Stage-2 phase order is corrected in
the top (module emits phase1 first; held one slot and re-muxed),
dsp_update at bit_cnt 1/17/33/49, INVERSE_SINC uses the OS4
pre-compensator coefficient set, and
unsupported combos (OS4 without FIFO, 128Fs, OS_FACTOR not in {1,2,4})
fail elaboration. Verified by `sim/os4_top_tb.sv` (protocol + cascade
golden, 256/512Fs and LJ) and synth/P&R. Latest resources
(2026-12-22, plain top, LFE5U-25F-6, after the slip_xfade
de-multiplier/multi-cycle rework in docs/os4-plan.md): 16/28
MULT18X18D, 3156 LUT4 + 873 CCU2C, 1933 FF, 14 DP16KD; placed MCK
Fmax 36.72 MHz vs the 25 MHz LPF constraint (worst path is the xfade
stage-B shift-add, no longer a DSP cascade).
Design intent:

Pure RTL: BCK stays 64Fs (2.8224 MHz at 44.1k in); the two 16-BCK gaps in
each frame become data windows, giving four continuous 16-bit windows.
LE goes high 15 BCK / low 1 BCK, falling after the LSB clock and before
the next MSB (17th) clock, latch spacing exactly 16 BCK. Datasheet
limits: LE high ≥1 clock, low ≥1 clock (low sits at the minimum;
`OS4_LE_LOW2=1` makes it 2 BCK for on-board A/B), input clock ≤10 MHz,
settling 1.5 µs typ vs 5.67 µs sample period at 176.4k. The datasheet
itself (Second Generation Systems) describes 4x/176.4kHz per channel as
within settling requirements. Conditions: Fs_in ≤48k (DAC ≤192k),
MCK ≥256Fs, FIFO clean-clock mode. No Fs detection in RTL — OS_FACTOR
is a build-time choice; 88.2/96k sources should use OS2, 176.4/192k NOS.

Second stage: 23-tap half-band (88.2→176.4k), passband ripple
−0.00004..+0.00002 dB, stopband ≥68.2k max −106.4 dB; phase1 is a pure
5-sample delay, phase0 is 12 MAC steps. Total MAC 88 steps/frame of 256
MCK cycles. Group delay +62 µs (total ~776 µs).

Expected benefit (model): 1st-order NS in-band noise −8.7 dB, but against
the PCM56 −96 dB floor the total THD+N gain is ~1.4–1.9 dB; first ZOH
image moves 68.2k→156.4k and drops ~7 dB before the analog LPF; ZOH
droop at 20k improves −0.75→−0.18 dB (INVERSE_SINC pre-compensator
residual −0.012 dB OS2 / −0.003 dB OS4 at 44.1k in).
Glitch rate does not double THD: major carry still occurs twice per
cycle, modelled glitch area rate +6–22%, THD change within seed noise.
Risks needing board A/B: LE low at datasheet minimum, LE/SDO
feedthrough tone moving to 176.4k (LPF attenuates it more), THD spec
only guaranteed at 44.1k latch rate.

## Model-quantified benefits

Calibrated behavioral model (`sim/software_only_model.py`, 1 kHz, OS2,
4 seeds, identical DAC instances per variant; coefficients derived
from each instance's true parameters = perfect-measurement bound).
Delta THD / THD+N vs baseline in dB (negative = better):

| Variant | 0 dBFS | -20 | -60 | -90 |
|---|---|---|---|---|
| sign-offset (exact) | -6.4/-3.2 | -11.8/-3.3 | -2.6/-1.2 | -0.2/+0.2 |
| sign-offset 0.5x | -3.3/-2.0 | -5.3/-2.2 | -1.4/-0.7 | 0.0/+0.1 |
| sign-offset 1.5x | -5.1/-2.7 | -4.8/-2.0 | -3.1/-1.3 | -0.1/+0.3 |
| sign-offset wrong sign | +4.7/+3.7 | +5.9/+4.2 | +2.6/+1.6 | -0.1/-0.1 |
| + per-half gain | -5.8/-3.0 | -11.9/-3.3 | -2.7/-1.2 | -0.2/+0.2 |
| glitch pulse (exact) | -0.1/-0.1 | -0.4/-0.2 | -0.1/0.0 | 0.0/0.0 |
| all comp | -5.9/-3.0 | -15.6/-3.4 | -2.8/-1.2 | -0.2/+0.2 |
| dither 0.5x | -0.1/-0.7 | 0.0/-1.0 | 0.0/-1.0 | +4.6/-1.9 |
| dither 1.5x | 0.0/+1.0 | +0.1/+1.3 | 0.0/+1.2 | -2.0/+2.1 |
| NS coeff 0.75 | 0.0/-0.2 | 0.0/-0.2 | 0.0/-0.2 | +0.3/-0.4 |
| OS4 cascade (model) | -0.1/-1.4 | 0.0/-1.9 | -0.1/-2.0 | -1.5/-5.2 |

Baseline THD/THD+N: -96.6/-94.9, -78.7/-76.2, -38.9/-36.2, -21.2/-8.2.
Model off coefficients (E/2): -0.05..+1.24 LSB16 per instance;
glitch amplitude 0.64 LSB16 at 88.2k.

Verdicts:
- **Sign-offset comp is the big win** (THD -6..-12 dB at 0/-20 dBFS)
  *if* the coefficient is measured per chip. +-50% error still helps;
  wrong sign hurts (+4..+6 dB). Magnitude gating (fade-in 0..16 LSB16)
  is essential: ungated, -90 dBFS THD worsens +17 dB (comp becomes a
  square wave larger than the signal, code sign is dither-dominated).
- Per-half gain adds ~nothing beyond sign-offset in this model.
- Glitch pulse comp: <=0.4 dB — framework only, keep off unless
  measurement shows a larger glitch than modelled.
- Dither 0.5x trades +4.6 dB THD at -90 (idle tones) for ~1 dB
  THD+N; unity stays default. NS coeff tuning is noise-level.
- DC blocker: prevents DC-induced clipping (model: -40 dBFS DC +
  FS sine THD -49.9 dB without). Note DC bias *improves* low-level
  THD in the model (-60 dBFS THD -58 vs -38.9, operating point moved
  off major carry) — the blocker is headroom insurance, default off.
- Slip crossfade (16 frames): click metric max|d2| 0.071 -> 0.022 FS
  (-10 dB) for a 1-sample repeat at 1 kHz/-6 dBFS; 32/64-frame fades
  diverge (linear extrapolation), so length is clamped to 16.
- OS4 model THD+N gain 1.4-2.0 dB (5.2 dB at -90), THD unchanged.
- OS4 bit-true verification: `make sim_bittrue_os4` all stages 0 mismatch (3256 dsp updates, 3254 tx samples), `make sim_bittrue_os4_lj` also PASS.

## Honest limits

- Compensation gains (items 1–2) exist only if coefficients match the
  actual chips; wrong sign/magnitude makes THD worse. They are a
  framework for after measurement, not a blind improvement.
- THD numbers are from the calibrated behavioral model
  (research-notes/pcm56-jtagg-soft-verify.md), not bench measurement.
- OS4 LE timing and feedthrough need on-board verification.
- JTAGG readout and ER2 calibration write path are simulation-verified only,
  like the rest of ecp5-JTAGG (dirtyJTAG on-board behavior not yet validated).
