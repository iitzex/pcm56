# PCM56 FPGA Audio DAC Controller

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)
[![Build Status](https://img.shields.io/badge/Toolchain-Yosys%20%2F%20nextpnr-blue)](https://yosyshq.net/yosys/)

Digital audio frontend for the classic Burr-Brown **PCM56** R-2R DAC, implemented in SystemVerilog on Lattice ECP5. Provides a complete clock-domain-isolated DSP pipeline with async FIFO jitter isolation, 2x half-band FIR oversampling, TPDF dither, and 1st-order noise shaping.

## Features

- **I2S / Left-Justified input** with input synchronizers
- **Async BRAM FIFO (4096 depth)** for clock domain crossing — decouples jittery I2S BCK from clean local master clock
  - Write domain: incoming BCK (jittery)
  - Read domain: local MCK (clean, via Amanero)
  - **Automatic fill-level recentering**: repeats a sample when FIFO approaches empty and drops one (extra mid-frame read) when it approaches full, preventing long-term drift with asynchronous clock sources
- **127-tap half-band FIR 2x oversampler** (passband -0.0003..+0.0002 dB to 20 kHz, stopband max -89.3 dB from 24.1 kHz at 44.1 kHz in; optional 15-tap inverse-sinc pre-compensator, off by default), MAC bursts at MCK rate after frame arrival, then quiet
- **Audio DSP pipeline**: 24-bit → 16-bit with TPDF dither + 1st-order error-feedback noise shaping
- **PCM56 serial transmitter** with synchronous clock-enable architecture
- **Output reclocking**: BCK outputs driven via ODDRX1F + DCCA global clock buffer for low-jitter DAC interface
- **Dual-mode**: Oversampling (OS) / Non-Oversampling (NOS) via compile-time defines

## Architecture

```text
 ┌─────────────────────────────────────────────────────────────────────────────┐
 │ I2S Source (Amanero)                                                        │
 │  BCK (jittery) ──────┬──────────┐                                          │
 │  LRCK ───── Sync ────┤ I2S      │                                          │
 │  DATA ───── Sync ────┤ Receiver │                                          │
 └───────────────────────┴────┬─────┘                                          │
                              │ 24-bit L/R                                     │
                              ▼                                                │
 ┌──────────────────────────────────────────────────────────────────────────┐ │
 │  Dirty Domain (BCK)              Async FIFO (4096×48bit, dual-clock BRAM)│ │
 │  wr_clk = bck_i    ──────────►   ┌──────────────────────────────┐        │ │
 │                                   │  Gray-code pointers         │        │ │
 │                                   │  Dual 2-flop CDC sync      │        │ │
 │                                   │  Registered almost_full/    │        │ │
 │                                   │  almost_empty watermarks    │        │ │
 │                                   └──────────┬───────────────────┘        │ │
 └──────────────────────────────────────────────┼────────────────────────────┘ │
                                                │ 48-bit dout                  │
                                                ▼                              │
 ┌──────────────────────────────────────────────────────────────────────────┐ │
 │  Clean Domain (MCK)          MCK via DCCA (global clock buffer)         │ │
 │                                                                          │ │
 │  Timing Generator ──► clean BCK (MCK/4)                                  │ │
 │                   ──► clean LRCK                                         │ │
 │                   ──► bit counter (64-step frame)                        │ │
 │                                                                          │ │
 │  FIFO Recentering:                                                       │ │
 │    almost_full  ──► extra mid-frame read, drop 1 word (decrease fill)                   │ │
 │    almost_empty ──► repeat one FIFO word (increase fill)                 │ │
 │                                                                          │ │
 │  FIR Filter (2x OS, 127-tap polyphase half-band)                        │ │
 │    MCK-rate MAC burst (~65 cycles), then quiet                    │ │
 │                                                                          │ │
 │  Audio DSP: TPDF dither + 1st-order error-feedback noise shaper          │ │
 │                                                                          │ │
 │  PCM56 Transmitter (posedge MCK with CE, serializer)                    │ │
 │                                                                          │ │
 │  Output IO: BCK via ODDRX1F + DCCA                                       │ │
 │             SDO/LE via IOBUF (SLEWRATE=FAST)                             │ │
 └───────────────────────────────────┬──────────────────────────────────────┘ │
                                     │                                        │
                                     ▼                                        │
                              PCM56 DAC (CH2/CH3)                             │
 └─────────────────────────────────────────────────────────────────────────────┘
```

## File Structure

- `rtl/i2s_top.sv` — Top-level: clock management, FIFO, module integration
- `rtl/async_fifo.sv` — Dual-clock async FIFO with registered watermarks
- `rtl/i2s_receiver.sv` — I2S / Left-Justified serial audio capture
- `rtl/input_sync.sv` — Double-flop input synchronizers
- `rtl/timing_gen.sv` — Clean BCK/LRCK generation from MCK
- `rtl/oversampler_fir.sv` — 127-tap polyphase half-band FIR (coefficients: sim/design_fir_coeffs.py)
- `rtl/audio_dsp.sv` — TPDF dither + 1st-order noise shaper
- `rtl/pcm56_transmitter.sv` — PCM56 serial interface driver
- `rtl/reset_sync.sv` — Power-on reset with domain-specific deassertion
- `pinmap.lpf` — ECP5 pin mapping and timing constraints
- `sim/i2s_tb.sv` — Testbench for behavioral simulation
- `docs/pcm56.pdf` — Hardware schematic (10 pages)

## Jitter Architecture

The design separates the I2S source domain from the DAC output domain at the async FIFO boundary:

| Domain | Clock | Role | Jitter handling |
|--------|-------|------|-----------------|
| **Dirty** | incoming BCK | I2S receiver, FIFO write | Jitter present on BCK, but only affects capture flops; CDC isolation prevents propagation |
| **Clean** | local MCK (Amanero) | timing gen, FIR, DSP, transmitter, output BCK | MCK is a clean dedicated clock; jitter-free output to DAC |

Amanero provides both the I2S signal and the local MCK, ensuring clean clock quality without additional PLL cleanup.

The FIFO bridges the two domains via Gray-code pointer CDC. Registered watermarks (`almost_full`/`almost_empty`) drive automatic recentering: when fill approaches overflow, extra words are read and discarded (rate-limited to one per 16 frames, with hysteresis) until the fill returns to half depth; when it approaches underflow, the current word is repeated instead of reading. This keeps the fill bounded with asynchronous source clocks (at the cost of an occasional dropped/repeated sample under sustained rate offset).

## Toolchain Requirements

- **Synthesis**: Yosys
- **Place & Route**: nextpnr-ecp5
- **Bitstream**: Project Trellis (ecppack)
- **Simulation**: Icarus Verilog
- **Programming**: openFPGALoader

Target device: Lattice ECP5-25K (CABGA256, speed grade 6)

## Usage

### Build (2x Oversampling, default)
```bash
make
```

### Build (Non-Oversampling)
```bash
make nos
```

### Run Simulation
```bash
make sim
```

### Program FPGA
```bash
make flash        # flash (non-volatile), OS mode
make load         # SRAM (volatile), OS mode
make flash_nos    # flash, NOS mode
make load_nos     # SRAM, NOS mode
```

### Clean
```bash
make clean
```

## License

MIT. See LICENSE file.


## Parameters (i2s_top)

- `FORMAT_I2S` 1=I2S, 0=Left-Justified; `INV_BCK` output BCK polarity.
- `ENABLE_OS` 2x FIR oversampling; `ENABLE_FIFO` async FIFO isolation.
- `MCK_PER_BCK` 2/4/8 = MCK 128/256/512Fs.
- `INVERSE_SINC` 1 = 15-tap input-rate inverse-sinc pre-compensator
  ahead of the half-band FIR (OS2/OS4 coefficient set by latch rate;
  20 kHz residual -0.012/-0.003 dB at 44.1 kHz in, stopband unchanged
  -89.3 dB; default off, ZOH droop -0.75/-0.18 dB remains). Build-time
  choice for Fs_in<=48k only (no Fs detection; 88.2/96k input would
  over-boost ~+0.56 dB), no effect in NOS mode.
- `INVERSE_SINC_HEADROOM` 1 (default) = scale pre-compensator output
  by -0.75 dB so the HF boost never clips (full-band level -0.75 dB);
  0 = unity gain, near-full-scale HF peaks saturate (clip, never
  wrap): 20 kHz sine clips above about -0.75 dBFS (OS2) /
  -0.18 dBFS (OS4).
- `FIFO_ADDR_WIDTH` FIFO depth 2^n frames (default 12 = 4096);
  `FIFO_PREFILL` frames to prefill before unmute (-1 = half depth,
  default; 0 = off/legacy). Centered mode: single-slip drop at 3/4
  depth / repeat at 1/4 depth (4-frame cooldown), bulk recenter under
  mute only on gross overfill (>=15/16), clock loss, or >=2048 frames
  of digital silence with off-center fill. Latency ~46 ms at 44.1 kHz.
- `SLIP_XFADE_LOG2` slip crossfade length 2^n frames (default 2 = 4
  frames, A/B in `sim/slip_xfade_ab.py`; 0 = off).
- `RX_WIDTH` input word width 16/20/24 (left-justified into 24);
  `SLOT_BITS` 32 (64Fs BCK) or 24 (48Fs).
- Clock-loss watchdog mutes to digital zero if no input frame arrives
  for 4096 MCK cycles (`dbg_mute_o`).

## Verification

`make sim_all` runs the full suite (bit-true stage comparison in
`sim/bittrue/`, drift/clock sweeps, HIL ILA capture in `sim/hil/`);
`make sim_soak`, `make sim_mutation`, and `make lint` are separate.
See `sim/bittrue/README.md`, `sim/hil/README.md`, `docs/commit-plan.md`.
