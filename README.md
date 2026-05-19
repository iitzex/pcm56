# PCM56 FPGA Audio DAC Controller

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)
[![Build Status](https://img.shields.io/badge/Toolchain-Yosys%20%2F%20nextpnr-blue)](https://yosyshq.net/yosys/)

An advanced, high-performance digital audio frontend for the classic Burr-Brown **PCM56** R-2R DAC. Implemented in SystemVerilog, this project provides a modern DSP pipeline to extract maximum fidelity from vintage silicon.

## 🚀 Features

- **Standard I2S Input**: Supports standard Philips I2S format with robust input synchronization.
- **Clock Domain Crossing (CDC)**: Integrated Asynchronous FIFO to decouple the I2S clock (BCK/LRCK) from the high-speed DSP processing clock, ensuring jitter-free operation.
- **31-Tap FIR Oversampling**: 
    - High-quality interpolation filter.
    - **Inverse Sinc (x/sin(x)) Compensation**: Corrects the high-frequency roll-off inherent in DAC sample-and-hold (Zero-Order Hold) output.
- **Advanced DSP Backend**:
    - **TPDF Dither**: Triangular Probability Density Function dithering to eliminate quantization distortion.
    - **1st-Order Noise Shaping**: Error-feedback architecture to shift quantization noise out of the audible band.
    - **Dual Coprime LFSRs**: High-periodicity pseudo-random generators for decorrelated dither.
- **PCM56 Transmitter**: Optimized timing for the PCM56 serial interface (COB/LE/CLK).
- **Dual-Mode Operation**: Supports both **Oversampling (OS)** and **Non-Oversampling (NOS)** modes via compile-time defines.

## 🏗 System Architecture

```text
I2S Input -> Input Sync -> I2S Receiver -> Async FIFO -> FIR Filter (2x OS) -> Audio DSP (Dither/NS) -> PCM56 Transmitter
                                          ^
                                          |
                                    Master Clock (30MHz+)
```

## 📂 File Structure

- `rtl/i2s_top.sv`: Top-level integration and clock management.
- `rtl/audio_dsp.sv`: TPDF Dither and 1st-order Error Feedback Noise Shaper.
- `rtl/oversampler_fir.sv`: 31-tap FIR interpolation filter with Inverse Sinc compensation.
- `rtl/pcm56_transmitter.sv`: Low-level timing controller for the PCM56 DAC.
- `rtl/async_fifo.sv`: High-reliability dual-clock FIFO for CDC.
- `sim/i2s_tb.sv`: Comprehensive testbench for behavioral simulation.

## 🛠 Toolchain & Requirements

This project targets the **Lattice ECP5** FPGA series and utilizes the open-source FOSS toolchain:

- **Synthesis**: [Yosys](https://yosyshq.net/yosys/)
- **Place & Route**: [nextpnr-ecp5](https://github.com/YosysHQ/nextpnr)
- **Bitstream Generation**: [Project Trellis (ecppack)](https://github.com/YosysHQ/prjtrellis)
- **Simulation**: [Icarus Verilog](http://iverilog.icarus.com/) & [GTKWave](http://gtkwave.sourceforge.net/)

## 💻 Usage

### Build for ECP5 (Default 2x Oversampling)
```bash
make all
```

### Build for Non-Oversampling (NOS) Mode
```bash
make nos
```

### Run Simulation
```bash
make sim
```

### Flash to Hardware (using openFPGALoader)
```bash
make flash
```

## 📜 License

This project is licensed under the MIT License - see the LICENSE file for details.

## 🤝 Contributing

Contributions are welcome! Whether it's optimizing the FIR coefficients, improving the noise shaper order, or porting to other FPGA platforms, feel free to open an issue or submit a PR.

---
*Developed with ❤️ for high-end audio enthusiasts.*
