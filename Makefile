# ==============================================================================
# PCM56x2 Project Makefile (SystemVerilog Edition)
# ==============================================================================
TARGET  := i2s_top
RTL_SRC := rtl/i2s_top.sv rtl/i2s_receiver.sv rtl/audio_dsp.sv rtl/pcm56_transmitter.sv rtl/oversampler_fir.sv rtl/oversampler2_fir.sv rtl/async_fifo.sv rtl/reset_sync.sv rtl/input_sync.sv rtl/timing_gen.sv rtl/calib_regs.sv rtl/dc_block.sv rtl/slip_xfade.sv
LPF     := pinmap.lpf
LOG_DIR := logs
BUILD_DIR := build

# FPGA Configuration (ECP5)
DEVICE  := --25k
PACKAGE := CABGA256
SPEED   := 6
FREQ    = 30
DEFINES := -DENABLE_OS=1 -DENABLE_FIFO=1

# Tools
YOSYS   := yosys
NEXTPNR := nextpnr-ecp5
ECPPACK := ecppack
IVERILOG:= iverilog
VVP     := vvp
OFL     := openFPGALoader -c dirtyJtag --freq 16000000

# ==============================================================================
# 預設目標：2x Oversampling 模式
# ==============================================================================
all: $(BUILD_DIR)/$(TARGET).bit

$(BUILD_DIR)/$(TARGET).json: $(RTL_SRC)
	@mkdir -p $(BUILD_DIR)
	$(YOSYS) -DENABLE_OS=1 -DENABLE_FIFO=1 -p "read_verilog -sv $(RTL_SRC); synth_ecp5 -top $(TARGET) -json $@"

# ==============================================================================
# NOS 模式目標：Non-Oversampling
# ==============================================================================
nos: $(BUILD_DIR)/$(TARGET)_nos.bit

$(BUILD_DIR)/$(TARGET)_nos.json: $(RTL_SRC)
	@mkdir -p $(BUILD_DIR)
	$(YOSYS) -DENABLE_FIFO=1 -p "read_verilog -sv $(RTL_SRC); synth_ecp5 -top $(TARGET) -json $@"

$(BUILD_DIR)/$(TARGET)_nos.config: $(BUILD_DIR)/$(TARGET)_nos.json $(LPF)
	$(NEXTPNR) $(DEVICE) --package $(PACKAGE) --speed $(SPEED) \
		--json $< --textcfg $@ --lpf $(LPF) --freq $(FREQ) --lpf-allow-unconstrained

$(BUILD_DIR)/$(TARGET)_nos.bit: $(BUILD_DIR)/$(TARGET)_nos.config
	$(ECPPACK) --compress --svf $(BUILD_DIR)/$(TARGET)_nos.svf $< $@

# ==============================================================================
# OS4 模式目標：4x Oversampling (Fs_in<=48k, MCK>=256Fs, FIFO clean-clock)
# ==============================================================================
os4: $(BUILD_DIR)/$(TARGET)_os4.bit

$(BUILD_DIR)/$(TARGET)_os4.json: $(RTL_SRC)
	@mkdir -p $(BUILD_DIR)
	$(YOSYS) -DENABLE_OS=1 -DENABLE_FIFO=1 -DOS4=1 -p "read_verilog -sv $(RTL_SRC); synth_ecp5 -top $(TARGET) -json $@"

$(BUILD_DIR)/$(TARGET)_os4.config: $(BUILD_DIR)/$(TARGET)_os4.json $(LPF)
	$(NEXTPNR) $(DEVICE) --package $(PACKAGE) --speed $(SPEED) \
		--json $< --textcfg $@ --lpf $(LPF) --freq $(FREQ) --lpf-allow-unconstrained

$(BUILD_DIR)/$(TARGET)_os4.bit: $(BUILD_DIR)/$(TARGET)_os4.config
	$(ECPPACK) --compress --svf $(BUILD_DIR)/$(TARGET)_os4.svf $< $@

# ==============================================================================
# 通用規則
# ==============================================================================
$(BUILD_DIR)/$(TARGET)_out.config: $(BUILD_DIR)/$(TARGET).json $(LPF)
	$(NEXTPNR) $(DEVICE) --package $(PACKAGE) --speed $(SPEED) \
		--json $< --textcfg $@ --lpf $(LPF) --freq $(FREQ) --lpf-allow-unconstrained

$(BUILD_DIR)/$(TARGET).bit: $(BUILD_DIR)/$(TARGET)_out.config
	$(ECPPACK) --compress --svf $(BUILD_DIR)/$(TARGET).svf $< $@

# ==============================================================================
# 燒錄
# ==============================================================================
flash: $(BUILD_DIR)/$(TARGET).bit
	$(OFL) -r -f $(BUILD_DIR)/$(TARGET).bit

flash_nos: $(BUILD_DIR)/$(TARGET)_nos.bit
	$(OFL) -r -f $(BUILD_DIR)/$(TARGET)_nos.bit

flash_os4: $(BUILD_DIR)/$(TARGET)_os4.bit
	$(OFL) -r -f $(BUILD_DIR)/$(TARGET)_os4.bit

load: $(BUILD_DIR)/$(TARGET).bit
	$(OFL) -m $<

load_nos: $(BUILD_DIR)/$(TARGET)_nos.bit
	$(OFL) -m $<

load_os4: $(BUILD_DIR)/$(TARGET)_os4.bit
	$(OFL) -m $<

clean:
	rm -rf $(BUILD_DIR) $(LOG_DIR) sim/output

sim:
	@mkdir -p $(BUILD_DIR)
	$(IVERILOG) -g2012 -DENABLE_OS=1 -DENABLE_FIFO=1 -o $(BUILD_DIR)/i2s_tb.vvp $(RTL_SRC) sim/i2s_tb.sv
	$(VVP) $(BUILD_DIR)/i2s_tb.vvp

# FIR golden model: exact-integer expected outputs generated from the RTL
# coefficients (also prints per-phase DC gain and frequency response).
sim_fir:
	@mkdir -p $(BUILD_DIR)
	python3 sim/gen_fir_vectors.py $(BUILD_DIR)/fir_vectors.hex
	$(IVERILOG) -g2012 -o $(BUILD_DIR)/fir_golden_tb.vvp rtl/oversampler_fir.sv sim/fir_golden_tb.sv
	$(VVP) $(BUILD_DIR)/fir_golden_tb.vvp

sim_nos:
	@mkdir -p $(BUILD_DIR)
	$(IVERILOG) -g2012 -DENABLE_FIFO=1 -o $(BUILD_DIR)/i2s_tb_nos.vvp $(RTL_SRC) sim/i2s_tb.sv
	$(VVP) $(BUILD_DIR)/i2s_tb_nos.vvp

VERILATOR := verilator

# Async FIFO unit test: boundaries, watermarks, randomized async scoreboard.
sim_fifo:
	@mkdir -p $(BUILD_DIR)
	$(IVERILOG) -g2012 -o $(BUILD_DIR)/async_fifo_tb.vvp rtl/async_fifo.sv sim/async_fifo_tb.sv
	$(VVP) $(BUILD_DIR)/async_fifo_tb.vvp

# Top-level FIFO drift/recentering scenarios (sequence-numbered input).
sim_drift:
	@mkdir -p $(BUILD_DIR)
	$(IVERILOG) -g2012 -DENABLE_OS=1 -DENABLE_FIFO=1 -o $(BUILD_DIR)/fifo_drift_tb.vvp $(RTL_SRC) sim/fifo_drift_tb.sv
	$(VVP) $(BUILD_DIR)/fifo_drift_tb.vvp

# Top-level 2x oversampling: I2S stimulus in, PCM56 serial decoded and
# compared sample-by-sample against the FIR golden model (+ sine gains).
sim_os:
	@mkdir -p $(BUILD_DIR)
	python3 sim/gen_os_stimulus.py $(BUILD_DIR)/os_stimulus.hex
	$(IVERILOG) -g2012 -DENABLE_OS=1 -DENABLE_FIFO=1 -o $(BUILD_DIR)/os_top_tb.vvp $(RTL_SRC) sim/os_top_tb.sv
	$(VVP) $(BUILD_DIR)/os_top_tb.vvp
	python3 sim/check_os_output.py

# Top-level 4x oversampling: protocol checks (4 LE windows/frame, LE
# high 15 / low 1 BCK, fall after LSB clock before next MSB clock,
# dsp_update phases) + decoded stream vs stage1+stage2 cascade golden.
sim_os4:
	@mkdir -p $(BUILD_DIR)
	python3 sim/gen_os_stimulus.py $(BUILD_DIR)/os_stimulus.hex
	$(IVERILOG) -g2012 -DENABLE_OS=1 -DENABLE_FIFO=1 -o $(BUILD_DIR)/os4_top_tb.vvp $(RTL_SRC) sim/os4_top_tb.sv
	$(VVP) $(BUILD_DIR)/os4_top_tb.vvp
	python3 sim/check_os4_output.py

sim_os4_512:
	@mkdir -p $(BUILD_DIR)
	python3 sim/gen_os_stimulus.py $(BUILD_DIR)/os_stimulus.hex
	$(IVERILOG) -g2012 -DENABLE_OS=1 -DENABLE_FIFO=1 -DOS4_TB_512 -o $(BUILD_DIR)/os4_top_tb_512.vvp $(RTL_SRC) sim/os4_top_tb.sv
	$(VVP) $(BUILD_DIR)/os4_top_tb_512.vvp
	python3 sim/check_os4_output.py

sim_os4_lj:
	@mkdir -p $(BUILD_DIR)
	python3 sim/gen_os_stimulus.py $(BUILD_DIR)/os_stimulus.hex
	$(IVERILOG) -g2012 -DENABLE_OS=1 -DENABLE_FIFO=1 -DOS4_TB_LJ -o $(BUILD_DIR)/os4_top_tb_lj.vvp $(RTL_SRC) sim/os4_top_tb.sv
	$(VVP) $(BUILD_DIR)/os4_top_tb_lj.vvp
	python3 sim/check_os4_output.py

# Bit-true stage comparison: dump RTL values at each pipeline stage
# (rx / FIFO / FIR / DSP state+output / TX serial) and compare exact
# against the Python model in sim/bittrue/model.py.
sim_bittrue:
	@mkdir -p $(BUILD_DIR)/bittrue
	python3 sim/bittrue/gen_stimulus.py $(BUILD_DIR)/bittrue
	$(IVERILOG) -g2012 -DENABLE_OS=1 -DENABLE_FIFO=1 -o $(BUILD_DIR)/stage_dump_tb.vvp $(RTL_SRC) sim/bittrue/stage_dump_tb.sv
	$(VVP) $(BUILD_DIR)/stage_dump_tb.vvp +outdir=$(BUILD_DIR)/bittrue
	python3 sim/bittrue/compare.py --dir $(BUILD_DIR)/bittrue --mode os

# Same stage comparison in NOS mode (FIR bypassed) and Left-Justified format.
sim_bittrue_nos:
	@mkdir -p $(BUILD_DIR)/bittrue_nos
	python3 sim/bittrue/gen_stimulus.py $(BUILD_DIR)/bittrue_nos
	$(IVERILOG) -g2012 -DENABLE_FIFO=1 -DBT_NOS -o $(BUILD_DIR)/stage_dump_nos.vvp $(RTL_SRC) sim/bittrue/stage_dump_tb.sv
	$(VVP) $(BUILD_DIR)/stage_dump_nos.vvp +outdir=$(BUILD_DIR)/bittrue_nos
	python3 sim/bittrue/compare.py --dir $(BUILD_DIR)/bittrue_nos --mode nos

# Bit-true stage comparison in OS4 mode (4x oversampling).
# Uses the Os4CascadeModel from sim/bittrue/model.py and the
# stage_dump_tb.sv OS4 probes (fir stage2 output, dsp input/output, tx serial).
sim_bittrue_os4:
	@mkdir -p $(BUILD_DIR)/bittrue_os4
	python3 sim/bittrue/gen_stimulus.py $(BUILD_DIR)/bittrue_os4
	$(IVERILOG) -g2012 -DENABLE_OS=1 -DENABLE_FIFO=1 -DOS4 -o $(BUILD_DIR)/stage_dump_os4.vvp $(RTL_SRC) sim/bittrue/stage_dump_tb.sv
	$(VVP) $(BUILD_DIR)/stage_dump_os4.vvp +outdir=$(BUILD_DIR)/bittrue_os4
	python3 sim/bittrue/compare.py --dir $(BUILD_DIR)/bittrue_os4 --mode os4

sim_bittrue_os4_lj:
	@mkdir -p $(BUILD_DIR)/bittrue_os4_lj
	python3 sim/bittrue/gen_stimulus.py $(BUILD_DIR)/bittrue_os4_lj
	$(IVERILOG) -g2012 -DENABLE_OS=1 -DENABLE_FIFO=1 -DOS4 -DBT_LJ -o $(BUILD_DIR)/stage_dump_os4_lj.vvp $(RTL_SRC) sim/bittrue/stage_dump_tb.sv
	$(VVP) $(BUILD_DIR)/stage_dump_os4_lj.vvp +outdir=$(BUILD_DIR)/bittrue_os4_lj
	python3 sim/bittrue/compare.py --dir $(BUILD_DIR)/bittrue_os4_lj --mode os4

sim_bittrue_lj:
	@mkdir -p $(BUILD_DIR)/bittrue_lj
	python3 sim/bittrue/gen_stimulus.py $(BUILD_DIR)/bittrue_lj
	$(IVERILOG) -g2012 -DENABLE_OS=1 -DENABLE_FIFO=1 -DBT_LJ -o $(BUILD_DIR)/stage_dump_lj.vvp $(RTL_SRC) sim/bittrue/stage_dump_tb.sv
	$(VVP) $(BUILD_DIR)/stage_dump_lj.vvp +outdir=$(BUILD_DIR)/bittrue_lj
	python3 sim/bittrue/compare.py --dir $(BUILD_DIR)/bittrue_lj --mode os

sim_bittrue_lj_nos:
	@mkdir -p $(BUILD_DIR)/bittrue_lj_nos
	python3 sim/bittrue/gen_stimulus.py $(BUILD_DIR)/bittrue_lj_nos
	$(IVERILOG) -g2012 -DENABLE_FIFO=1 -DBT_NOS -DBT_LJ -o $(BUILD_DIR)/stage_dump_lj_nos.vvp $(RTL_SRC) sim/bittrue/stage_dump_tb.sv
	$(VVP) $(BUILD_DIR)/stage_dump_lj_nos.vvp +outdir=$(BUILD_DIR)/bittrue_lj_nos
	python3 sim/bittrue/compare.py --dir $(BUILD_DIR)/bittrue_lj_nos --mode nos

# Clock-ratio / drift sweep (same stage comparison, different clocks).
sim_bittrue_512:
	@mkdir -p $(BUILD_DIR)/bittrue_512
	python3 sim/bittrue/gen_stimulus.py $(BUILD_DIR)/bittrue_512
	$(IVERILOG) -g2012 -DENABLE_OS=1 -DENABLE_FIFO=1 -DBT_MCK_DIV8 -o $(BUILD_DIR)/stage_dump_512.vvp $(RTL_SRC) sim/bittrue/stage_dump_tb.sv
	$(VVP) $(BUILD_DIR)/stage_dump_512.vvp +outdir=$(BUILD_DIR)/bittrue_512 +mck_half=10
	python3 sim/bittrue/compare.py --dir $(BUILD_DIR)/bittrue_512 --mode os

sim_bittrue_128:
	@mkdir -p $(BUILD_DIR)/bittrue_128
	python3 sim/bittrue/gen_stimulus.py $(BUILD_DIR)/bittrue_128
	$(IVERILOG) -g2012 -DENABLE_OS=1 -DENABLE_FIFO=1 -DBT_MCK_DIV2 -o $(BUILD_DIR)/stage_dump_128.vvp $(RTL_SRC) sim/bittrue/stage_dump_tb.sv
	$(VVP) $(BUILD_DIR)/stage_dump_128.vvp +outdir=$(BUILD_DIR)/bittrue_128 +mck_half=40
	python3 sim/bittrue/compare.py --dir $(BUILD_DIR)/bittrue_128 --mode os

sim_bittrue_phase:
	@mkdir -p $(BUILD_DIR)/bittrue_phase
	python3 sim/bittrue/gen_stimulus.py $(BUILD_DIR)/bittrue_phase
	$(IVERILOG) -g2012 -DENABLE_OS=1 -DENABLE_FIFO=1 -o $(BUILD_DIR)/stage_dump_phase.vvp $(RTL_SRC) sim/bittrue/stage_dump_tb.sv
	$(VVP) $(BUILD_DIR)/stage_dump_phase.vvp +outdir=$(BUILD_DIR)/bittrue_phase +bck_phase=37
	python3 sim/bittrue/compare.py --dir $(BUILD_DIR)/bittrue_phase --mode os

# Input rate drift: slow input repeats frames, fast input fills the FIFO;
# fifo stage is checked as sequence integrity (repeat/drop only), all
# downstream stages remain bit-true exact.
sim_bittrue_drift_slow:
	@mkdir -p $(BUILD_DIR)/bittrue_drift_slow
	python3 sim/bittrue/gen_stimulus.py $(BUILD_DIR)/bittrue_drift_slow
	$(IVERILOG) -g2012 -DENABLE_OS=1 -DENABLE_FIFO=1 -o $(BUILD_DIR)/stage_dump_ds.vvp $(RTL_SRC) sim/bittrue/stage_dump_tb.sv
	$(VVP) $(BUILD_DIR)/stage_dump_ds.vvp +outdir=$(BUILD_DIR)/bittrue_drift_slow +bck_half=88
	python3 sim/bittrue/compare.py --dir $(BUILD_DIR)/bittrue_drift_slow --mode os --drift

sim_bittrue_drift_fast:
	@mkdir -p $(BUILD_DIR)/bittrue_drift_fast
	python3 sim/bittrue/gen_stimulus.py $(BUILD_DIR)/bittrue_drift_fast
	$(IVERILOG) -g2012 -DENABLE_OS=1 -DENABLE_FIFO=1 -o $(BUILD_DIR)/stage_dump_df.vvp $(RTL_SRC) sim/bittrue/stage_dump_tb.sv
	$(VVP) $(BUILD_DIR)/stage_dump_df.vvp +outdir=$(BUILD_DIR)/bittrue_drift_fast +bck_half=72
	python3 sim/bittrue/compare.py --dir $(BUILD_DIR)/bittrue_drift_fast --mode os --drift

sim_bittrue_is:
	@mkdir -p $(BUILD_DIR)/bittrue_is
	python3 sim/bittrue/gen_stimulus.py $(BUILD_DIR)/bittrue_is
	$(IVERILOG) -g2012 -DENABLE_OS=1 -DENABLE_FIFO=1 -DBT_IS -o $(BUILD_DIR)/stage_dump_is.vvp $(RTL_SRC) sim/bittrue/stage_dump_tb.sv
	$(VVP) $(BUILD_DIR)/stage_dump_is.vvp +outdir=$(BUILD_DIR)/bittrue_is
	python3 sim/bittrue/compare.py --dir $(BUILD_DIR)/bittrue_is --mode os --inverse-sinc --headroom

# OS4 + inverse-sinc pre-compensator (OS4 coefficient set).
sim_bittrue_os4_is:
	@mkdir -p $(BUILD_DIR)/bittrue_os4_is
	python3 sim/bittrue/gen_stimulus.py $(BUILD_DIR)/bittrue_os4_is
	$(IVERILOG) -g2012 -DENABLE_OS=1 -DENABLE_FIFO=1 -DOS4 -DBT_IS -o $(BUILD_DIR)/stage_dump_os4_is.vvp $(RTL_SRC) sim/bittrue/stage_dump_tb.sv
	$(VVP) $(BUILD_DIR)/stage_dump_os4_is.vvp +outdir=$(BUILD_DIR)/bittrue_os4_is
	python3 sim/bittrue/compare.py --dir $(BUILD_DIR)/bittrue_os4_is --mode os4 --inverse-sinc --headroom

# 128Fs + inverse-sinc: precomp partial precompute must not extend the
# 65-MCK phase-0 burst (deadline ~66 MCK at 128Fs).
sim_bittrue_128_is:
	@mkdir -p $(BUILD_DIR)/bittrue_128_is
	python3 sim/bittrue/gen_stimulus.py $(BUILD_DIR)/bittrue_128_is
	$(IVERILOG) -g2012 -DENABLE_OS=1 -DENABLE_FIFO=1 -DBT_MCK_DIV2 -DBT_IS -o $(BUILD_DIR)/stage_dump_128_is.vvp $(RTL_SRC) sim/bittrue/stage_dump_tb.sv
	$(VVP) $(BUILD_DIR)/stage_dump_128_is.vvp +outdir=$(BUILD_DIR)/bittrue_128_is +mck_half=40
	python3 sim/bittrue/compare.py --dir $(BUILD_DIR)/bittrue_128_is --mode os --inverse-sinc --headroom

# OS2 + inverse-sinc + -0.75 dB headroom scaling (PRECOMP_HEADROOM).
sim_bittrue_is_hr:
	@mkdir -p $(BUILD_DIR)/bittrue_is_hr
	python3 sim/bittrue/gen_stimulus.py $(BUILD_DIR)/bittrue_is_hr
	$(IVERILOG) -g2012 -DENABLE_OS=1 -DENABLE_FIFO=1 -DBT_IS -DBT_IS_HR -o $(BUILD_DIR)/stage_dump_is_hr.vvp $(RTL_SRC) sim/bittrue/stage_dump_tb.sv
	$(VVP) $(BUILD_DIR)/stage_dump_is_hr.vvp +outdir=$(BUILD_DIR)/bittrue_is_hr
	python3 sim/bittrue/compare.py --dir $(BUILD_DIR)/bittrue_is_hr --mode os --inverse-sinc --headroom

sim_bittrue_prefill:
	@mkdir -p $(BUILD_DIR)/bittrue_prefill
	python3 sim/bittrue/gen_stimulus.py $(BUILD_DIR)/bittrue_prefill
	$(IVERILOG) -g2012 -DENABLE_OS=1 -DENABLE_FIFO=1 -DBT_PREFILL -o $(BUILD_DIR)/stage_dump_pf.vvp $(RTL_SRC) sim/bittrue/stage_dump_tb.sv
	$(VVP) $(BUILD_DIR)/stage_dump_pf.vvp +outdir=$(BUILD_DIR)/bittrue_prefill
	python3 sim/bittrue/compare.py --dir $(BUILD_DIR)/bittrue_prefill --mode os

sim_bittrue_slot24:
	@mkdir -p $(BUILD_DIR)/bittrue_slot24
	python3 sim/bittrue/gen_stimulus.py $(BUILD_DIR)/bittrue_slot24
	$(IVERILOG) -g2012 -DENABLE_OS=1 -DENABLE_FIFO=1 -DBT_SLOT24_RX20 -o $(BUILD_DIR)/stage_dump_s24.vvp $(RTL_SRC) sim/bittrue/stage_dump_tb.sv
	$(VVP) $(BUILD_DIR)/stage_dump_s24.vvp +outdir=$(BUILD_DIR)/bittrue_slot24 +bck_half=106.667
	python3 sim/bittrue/compare.py --dir $(BUILD_DIR)/bittrue_slot24 --mode os --rx-width 20

# Lint: iverilog -Wall, must be warning-free. (Yosys structural check is
# covered by synth: "Found and reported 0 problems".)
lint:
	@mkdir -p $(BUILD_DIR)
	@$(IVERILOG) -g2012 -Wall -DENABLE_OS=1 -DENABLE_FIFO=1 -o $(BUILD_DIR)/lint.vvp $(RTL_SRC) sim/bittrue/stage_dump_tb.sv 2> $(BUILD_DIR)/lint.log; \
	if [ -s $(BUILD_DIR)/lint.log ]; then cat $(BUILD_DIR)/lint.log; echo "[LINT] FAIL"; exit 1; fi; \
	echo "[LINT] PASS: iverilog -Wall clean"

sim_reset:
	@mkdir -p $(BUILD_DIR)
	$(IVERILOG) -g2012 -DENABLE_OS=1 -DENABLE_FIFO=1 -o $(BUILD_DIR)/reset_tb.vvp $(RTL_SRC) sim/reset_tb.sv
	$(VVP) $(BUILD_DIR)/reset_tb.vvp

# Long random soak (8000 random frames through the bit-true chain).
sim_soak:
	@mkdir -p $(BUILD_DIR)/bittrue_soak
	python3 sim/bittrue/gen_stimulus.py $(BUILD_DIR)/bittrue_soak 8000
	$(IVERILOG) -g2012 -DENABLE_OS=1 -DENABLE_FIFO=1 -o $(BUILD_DIR)/stage_dump_soak.vvp $(RTL_SRC) sim/bittrue/stage_dump_tb.sv
	$(VVP) $(BUILD_DIR)/stage_dump_soak.vvp +outdir=$(BUILD_DIR)/bittrue_soak
	python3 sim/bittrue/compare.py --dir $(BUILD_DIR)/bittrue_soak --mode os

sim_mutation:
	IVERILOG="$(IVERILOG)" VVP="$(VVP)" python3 sim/mutation_test.py

# Software-only compensation modules unit tests (calib/dc/xfade/fir2/dsp).
sim_sw:
	@mkdir -p $(BUILD_DIR)
	$(IVERILOG) -g2012 -o $(BUILD_DIR)/software_only_tb.vvp rtl/calib_regs.sv rtl/dc_block.sv rtl/slip_xfade.sv rtl/oversampler2_fir.sv rtl/audio_dsp.sv sim/software_only_tb.sv
	$(VVP) $(BUILD_DIR)/software_only_tb.vvp

sim_mute:
	@mkdir -p $(BUILD_DIR)
	$(IVERILOG) -g2012 -DENABLE_OS=1 -DENABLE_FIFO=1 -o $(BUILD_DIR)/clock_loss_tb.vvp $(RTL_SRC) sim/clock_loss_tb.sv
	$(VVP) $(BUILD_DIR)/clock_loss_tb.vvp

# Hardware-in-the-loop: PCM56 + ecp5-JTAGG BRAM ILA capture chain,
# simulated end to end (TAP model readout -> CSV -> model comparison).
# On the board, ila_read.py over dirtyJTAG replaces the TAP model.
# Override with JTAGG_DIR=/path/to/ecp5-JTAGG if the sibling repo lives elsewhere.
JTAGG_DIR ?= ../../ecp5/ecp5-JTAGG
# Multi-seed random sweep: SEED_COUNT seeds x bittrue (300 random) + FIFO.
SEED_COUNT ?= 10
sim_seed_sweep:
	@mkdir -p $(BUILD_DIR)/seed_sweep
	$(IVERILOG) -g2012 -DENABLE_OS=1 -DENABLE_FIFO=1 -o $(BUILD_DIR)/stage_dump_tb.vvp $(RTL_SRC) sim/bittrue/stage_dump_tb.sv
	$(IVERILOG) -g2012 -o $(BUILD_DIR)/async_fifo_tb.vvp rtl/async_fifo.sv sim/async_fifo_tb.sv
	@fail=0; for seed in $$(seq 1 $(SEED_COUNT)); do \
	  echo "[SEED] $$seed"; \
	  python3 sim/bittrue/gen_stimulus.py $(BUILD_DIR)/seed_sweep 300 $$seed > /dev/null; \
	  $(VVP) $(BUILD_DIR)/stage_dump_tb.vvp +outdir=$(BUILD_DIR)/seed_sweep > /dev/null || fail=1; \
	  python3 sim/bittrue/compare.py --dir $(BUILD_DIR)/seed_sweep --mode os > $(BUILD_DIR)/seed_sweep/log.txt || fail=1; \
	  grep -q "PASS: all stages" $(BUILD_DIR)/seed_sweep/log.txt || { fail=1; cat $(BUILD_DIR)/seed_sweep/log.txt; }; \
	  $(VVP) $(BUILD_DIR)/async_fifo_tb.vvp +seed=$$seed > $(BUILD_DIR)/seed_sweep/fifo.txt || fail=1; \
	  grep -q PASS $(BUILD_DIR)/seed_sweep/fifo.txt || { fail=1; cat $(BUILD_DIR)/seed_sweep/fifo.txt; }; \
	done; \
	if [ $$fail -eq 0 ]; then echo "[SEED] PASS: $(SEED_COUNT) seeds x bittrue+fifo"; else echo "[SEED] FAIL"; exit 1; fi

sim_jitter:
	@mkdir -p $(BUILD_DIR)
	$(IVERILOG) -g2012 -o $(BUILD_DIR)/jitter_monitor_tb.vvp sim/hil/jitter_monitor.sv sim/hil/jitter_monitor_tb.sv
	$(VVP) $(BUILD_DIR)/jitter_monitor_tb.vvp
	@printf 'index,ch0,ch1,ch2,ch3\n0,%d,0,0,0\n1,%d,0,0,0\n2,%d,0,0,0\n3,%d,0,0,0\n' 	  $$(( (256<<16) | (500<<3) | 2 )) $$(( (258<<16) | (501<<3) | 2 )) 	  $$(( (254<<16) | (502<<3) | 3 )) $$(( (256<<16) | (503<<3) | 2 )) 	  > $(BUILD_DIR)/jitter_demo.csv
	python3 sim/hil/analyze_jitter.py $(BUILD_DIR)/jitter_demo.csv

HIL_SRC := $(RTL_SRC) rtl/jtagg_calib_loader.sv sim/hil/pcm56_ila_top.sv sim/hil/jitter_monitor.sv
JTAGG_RTL := $(JTAGG_DIR)/rtl/ecp5_jtagg_ila.v $(JTAGG_DIR)/rtl/ecp5_jtagg_debug.v $(JTAGG_DIR)/rtl/datapath_ila_bram.v

sim_hil:
	@mkdir -p $(BUILD_DIR)/hil
	python3 sim/bittrue/gen_stimulus.py $(BUILD_DIR)/hil
	$(IVERILOG) -g2012 -DSIM -DCALIB_WR_PORTS -DENABLE_OS=1 -DENABLE_FIFO=1 -I$(JTAGG_DIR)/tb -o $(BUILD_DIR)/pcm56_ila_tb.vvp $(HIL_SRC) $(JTAGG_RTL) sim/hil/pcm56_ila_tb.sv
	$(VVP) $(BUILD_DIR)/pcm56_ila_tb.vvp
	python3 sim/hil/ila_capture_to_stage.py $(BUILD_DIR)/hil/capture.csv --src 0 --out $(BUILD_DIR)/hil/dsp_out.txt --stimulus $(BUILD_DIR)/hil/stimulus.csv

# OS4 variant of the HIL chain: identical capture + ER2 calibration write
# checks at the 4x dsp_update rate, compared against the stage1+stage2
# cascade bit-true model (sim/bittrue/model.py Os4CascadeModel).
sim_hil_os4:
	@mkdir -p $(BUILD_DIR)/hil
	python3 sim/bittrue/gen_stimulus.py $(BUILD_DIR)/hil
	$(IVERILOG) -g2012 -DSIM -DOS4=1 -DCALIB_WR_PORTS -DENABLE_OS=1 -DENABLE_FIFO=1 -I$(JTAGG_DIR)/tb -o $(BUILD_DIR)/pcm56_ila_tb_os4.vvp $(HIL_SRC) $(JTAGG_RTL) sim/hil/pcm56_ila_tb.sv
	$(VVP) $(BUILD_DIR)/pcm56_ila_tb_os4.vvp
	python3 sim/hil/ila_capture_to_stage.py $(BUILD_DIR)/hil/capture.csv --src 0 --os4 --out $(BUILD_DIR)/hil/dsp_out_os4.txt --stimulus $(BUILD_DIR)/hil/stimulus.csv

# Unit test for the ER2 calibration image decoder.
sim_calib_loader:
	@mkdir -p $(BUILD_DIR)
	$(IVERILOG) -g2012 -Wall -o $(BUILD_DIR)/jtagg_calib_loader_tb.vvp rtl/jtagg_calib_loader.sv sim/hil/jtagg_calib_loader_tb.sv
	$(VVP) $(BUILD_DIR)/jtagg_calib_loader_tb.vvp

# Synthesize the ILA wrapper top (JTAGG primitive, no LPF pins needed).
synth_hil:
	@mkdir -p $(BUILD_DIR)
	$(YOSYS) -DENABLE_OS=1 -DENABLE_FIFO=1 -DCALIB_WR_PORTS -p "read_verilog -sv $(HIL_SRC); read_verilog $(JTAGG_RTL); synth_ecp5 -top pcm56_ila_top -json $(BUILD_DIR)/pcm56_ila_top.json"
	$(NEXTPNR) --25k --package CABGA256 --speed 6 --json $(BUILD_DIR)/pcm56_ila_top.json --textcfg $(BUILD_DIR)/pcm56_ila_top.config --lpf pinmap.lpf --freq 30 --lpf-allow-unconstrained
	$(ECPPACK) $(BUILD_DIR)/pcm56_ila_top.config $(BUILD_DIR)/pcm56_ila_top.bit

# OS4 variant of the HIL build. Resources (2026-12-22, after the slip_xfade
# de-multiplier rework): 20/28 MULT18X18D, 8353 TRELLIS_COMB, 15 DP16KD.
# MCK timing is placement-sensitive (routing-congestion-bound ILA probe path
# into the DSP error register): default seed 24.79 MHz FAIL vs the 25 MHz LPF
# constraint, explicit seeds 1..4 all PASS (26.93/25.15/25.37/26.80), so pin
# --seed 1 for a reproducible fit. See docs/os4-plan.md.
synth_hil_os4:
	@mkdir -p $(BUILD_DIR)
	$(YOSYS) -DENABLE_OS=1 -DENABLE_FIFO=1 -DOS4=1 -DCALIB_WR_PORTS -p "read_verilog -sv $(HIL_SRC); read_verilog $(JTAGG_RTL); synth_ecp5 -top pcm56_ila_top -json $(BUILD_DIR)/pcm56_ila_top_os4.json"
	$(NEXTPNR) --25k --package CABGA256 --speed 6 --json $(BUILD_DIR)/pcm56_ila_top_os4.json --textcfg $(BUILD_DIR)/pcm56_ila_top_os4.config --lpf pinmap.lpf --freq 30 --lpf-allow-unconstrained --seed 1
	$(ECPPACK) $(BUILD_DIR)/pcm56_ila_top_os4.config $(BUILD_DIR)/pcm56_ila_top_os4.bit

# RTL constants vs design/model constants (coefficient typo guard).
# End-to-end calib load path: ER2 -> loader -> calib_regs -> audio_dsp.
sim_calib_chain:
	$(IVERILOG) -g2012 -Wall -o $(BUILD_DIR)/calib_chain_tb.vvp rtl/jtagg_calib_loader.sv rtl/calib_regs.sv rtl/audio_dsp.sv sim/hil/calib_chain_tb.sv
	$(VVP) $(BUILD_DIR)/calib_chain_tb.vvp

sim_coeff:
	python3 sim/check_coeff_drift.py
	python3 sim/check_inverse_sinc.py

# Tier-0 FIFO verification (2026-12-22): Python model random/boundary,
# slip_xfade+jitter_monitor unit bit-true, Verilator RTL random sweep.
sim_tier0_model:
	python3 sim/tier0/model_random.py

sim_tier0_xfade:
	@mkdir -p $(BUILD_DIR)/tier0
	$(IVERILOG) -g2012 -Wall -o $(BUILD_DIR)/tier0/xfade_unit_tb.vvp sim/tier0/xfade_unit_tb.sv rtl/slip_xfade.sv sim/hil/jitter_monitor.sv
	$(VVP) $(BUILD_DIR)/tier0/xfade_unit_tb.vvp +out=$(BUILD_DIR)/tier0/xfade_dump.txt +seed=1 +frames=150000
	python3 sim/tier0/check_xfade_dump.py $(BUILD_DIR)/tier0/xfade_dump.txt

sim_tier0_random:
	python3 sim/tier0/run_rtl_random.py --seeds-per-config 18 --jobs 3

sim_all: sim_sw sim sim_fir sim_fifo sim_drift sim_os sim_bittrue sim_bittrue_nos sim_bittrue_lj sim_bittrue_lj_nos sim_bittrue_512 sim_bittrue_128 sim_bittrue_phase sim_bittrue_drift_slow sim_bittrue_drift_fast sim_bittrue_is sim_bittrue_os4_is sim_bittrue_128_is sim_bittrue_is_hr sim_bittrue_prefill sim_bittrue_slot24 sim_bittrue_os4 sim_bittrue_os4_lj sim_mute sim_reset sim_soak sim_jitter sim_hil sim_hil_os4 sim_calib_loader sim_calib_chain sim_coeff

.PHONY: sim_bittrue_os4_is sim_bittrue_128_is sim_bittrue_is_hr sim_calib_chain lint synth_hil synth_hil_os4 all nos os4 flash flash_nos flash_os4 load load_nos load_os4 clean sim sim_fir sim_fifo sim_drift sim_os sim_os4 sim_bittrue sim_bittrue_nos sim_bittrue_lj sim_bittrue_lj_nos sim_bittrue_512 sim_bittrue_128 sim_bittrue_phase sim_bittrue_drift_slow sim_bittrue_drift_fast sim_bittrue_is sim_bittrue_prefill sim_bittrue_slot24 sim_mute sim_reset sim_soak sim_jitter sim_hil sim_hil_os4 sim_calib_loader sim_calib_chain sim_coeff sim_all sim_tier0_model sim_tier0_xfade sim_tier0_random probe probe_flash reset ofl_info list_all

# ==============================================================================
# 偵測與測試 (openFPGALoader)
# ==============================================================================
# 基礎偵測
probe:
	$(OFL) --detect
	$(OFL) --detect -f
	$(OFL) --scan-usb
