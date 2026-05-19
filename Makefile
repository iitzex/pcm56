# ==============================================================================
# PCM56x2 Project Makefile (Updated for NOS/2x Selection)
# ==============================================================================
TARGET  := i2s_top
RTL_SRC := rtl/i2s_top.v rtl/i2s_receiver.v rtl/audio_dsp.v rtl/pcm56_transmitter.v rtl/oversampler_2x.v rtl/async_fifo.v rtl/reset_sync.v rtl/input_sync.v rtl/timing_gen.v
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
OFL     := openFPGALoader -c dirtyJtag

# ==============================================================================
# 預設目標：2x Oversampling 模式
# ==============================================================================
all: $(BUILD_DIR)/$(TARGET).bit

$(BUILD_DIR)/$(TARGET).json: $(RTL_SRC)
	@mkdir -p $(BUILD_DIR)
	$(YOSYS) -DENABLE_OS=1 -DENABLE_FIFO=1 -p "synth_ecp5 -top $(TARGET) -json $@" $(RTL_SRC)

# ==============================================================================
# NOS 模式目標：Non-Oversampling
# ==============================================================================
nos: $(BUILD_DIR)/$(TARGET)_nos.bit

$(BUILD_DIR)/$(TARGET)_nos.json: $(RTL_SRC)
	@mkdir -p $(BUILD_DIR)
	$(YOSYS) -DENABLE_FIFO=1 -p "synth_ecp5 -top $(TARGET) -json $@" $(RTL_SRC)

$(BUILD_DIR)/$(TARGET)_nos.config: $(BUILD_DIR)/$(TARGET)_nos.json $(LPF)
	$(NEXTPNR) $(DEVICE) --package $(PACKAGE) --speed $(SPEED) \
		--json $< --textcfg $@ --lpf $(LPF) --freq $(FREQ) --lpf-allow-unconstrained

$(BUILD_DIR)/$(TARGET)_nos.bit: $(BUILD_DIR)/$(TARGET)_nos.config
	$(ECPPACK) --compress --svf $(BUILD_DIR)/$(TARGET)_nos.svf $< $@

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

clean:
	rm -rf $(BUILD_DIR) $(LOG_DIR) sim/output

sim:
	@mkdir -p $(BUILD_DIR)
	$(IVERILOG) -DENABLE_OS=1 -DENABLE_FIFO=1 -o $(BUILD_DIR)/i2s_tb.vvp $(RTL_SRC) sim/i2s_tb.v
	$(VVP) $(BUILD_DIR)/i2s_tb.vvp

.PHONY: all nos flash flash_nos clean sim
