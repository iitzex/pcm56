# ==============================================================================
# PCM56x2 Project Makefile (SystemVerilog Edition)
# ==============================================================================
TARGET  := i2s_top
RTL_SRC := rtl/i2s_top.sv rtl/i2s_receiver.sv rtl/audio_dsp.sv rtl/pcm56_transmitter.sv rtl/oversampler_fir.sv rtl/async_fifo.sv rtl/reset_sync.sv rtl/input_sync.sv rtl/timing_gen.sv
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

load: $(BUILD_DIR)/$(TARGET).bit
	$(OFL) -m $<

load_nos: $(BUILD_DIR)/$(TARGET)_nos.bit
	$(OFL) -m $<

clean:
	rm -rf $(BUILD_DIR) $(LOG_DIR) sim/output

sim:
	@mkdir -p $(BUILD_DIR)
	$(IVERILOG) -g2012 -DENABLE_OS=1 -DENABLE_FIFO=1 -o $(BUILD_DIR)/i2s_tb.vvp $(RTL_SRC) sim/i2s_tb.sv
	$(VVP) $(BUILD_DIR)/i2s_tb.vvp

.PHONY: all nos flash flash_nos load load_nos clean sim probe probe_flash reset ofl_info list_all

# ==============================================================================
# 偵測與測試 (openFPGALoader)
# ==============================================================================
# 基礎偵測
probe:
	$(OFL) --detect
	$(OFL) --detect -f
	$(OFL) --scan-usb
