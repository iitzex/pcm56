// ==============================================================================
// PCM56 + ecp5-JTAGG BRAM ILA wrapper (hardware-in-the-loop stage capture)
//
// Wraps i2s_top with the ecp5-JTAGG debug/ILA core (sibling repo
// ../../ecp5/ecp5-JTAGG, rtl/ecp5_jtagg_ila.v) so internal stage values can be
// captured on the board over dirtyJTAG and compared against the bit-true
// software model (sim/bittrue/model.py) via sim/hil/ila_capture_to_stage.py.
//
// ILA sample sources (CAPTURE_SRC parameter, one 32-bit word per strobe):
//   0: {dsp_left[15:0], dsp_right[15:0]}        strobe = dsp_update (+1 MCK)
//   1: {stage_left[23:0], fifo_fill[12:5]}       strobe = frame_done
//   2: {dsp_in_left[23:0], 5'd0, valid, fill[1:0]} strobe = dsp_update
// Probe channels (instantaneous, JTCK-synchronized):
//   ch0 {dsp_left, dsp_right}   ch1 {stage_left, fifo_fill[12:5]}
//   ch2 {dsp_in_left, flags}    ch3 {stage_right, fifo_fill[12:5]}
//   ch4 calib_regs.rdata_o = {8'hC5, payload[23:0]} for last written addr
// Runtime calibration writes (CALIB_WR_PORTS build): jtagg_calib_loader
// decodes count-framed ER2 0x60 (start) + 4 x 7-bit LSB-first chunks of
// {addr[3:0], data[23:0]} and writes calib_regs; read ch4 back to verify.
// ILA channels follow at CHANNELS..CHANNELS+2 (status/data/status2);
// host readout: ../../ecp5/ecp5-JTAGG/host/ila_read.py --channels 5 --out cap.csv
//
// NOTE: ecp5-JTAGG is simulation-verified but not yet hardware-validated;
// first board use must validate the JTAGG readout itself before trusting
// captured stage values.
// ==============================================================================
module pcm56_ila_top #(
    parameter int FORMAT_I2S  = 1,
    parameter int ENABLE_OS   = 1,
    parameter int MCK_PER_BCK = 4,
    parameter int CAPTURE_SRC = 0,
    parameter int ILA_DEPTH   = 512,
    parameter int ILA_POST    = 128,
    parameter int AUTO_ARM    = 1,  // arm pulse after reset release
    parameter int AUTO_TRIGGER_SAMPLES = 384  // trigger after N samples (0=never; default fills 512-deep ILA pre-trigger)
) (
    input  logic mck_i,
    input  logic rst_ni,
    input  logic lrck_i,
    input  logic bck_i,
    input  logic data_i,

    output logic bck2_o,
    output logic le2_o,
    output logic sdo2_o,
    output logic bck3_o,
    output logic le3_o,
    output logic sdo3_o

    // No ila_* board pins: arm/trigger are generated internally
    // (AUTO_ARM / AUTO_TRIGGER_SAMPLES), frozen state is read over JTAGG.
);

    logic [23:0] dbg_stage_left, dbg_stage_right;
    logic [23:0] dbg_dsp_in_left, dbg_dsp_in_right;
    logic [15:0] dbg_dsp_left, dbg_dsp_right;
    logic        dbg_frame_done, dbg_dsp_update, dbg_fifo_valid;
    logic        dbg_mute, dbg_rx_frame_done;
    logic        ila_frozen_int;
    logic        dbg_mck_buf;
    logic [12:0] dbg_fifo_fill;
    logic        dbg_slip;
    // The coverage harness (sim/coverage/cov_hil.sv) drives the ER2 stream
    // (toggle + 7-bit payload) to exercise the calibration write path
    // without a TAP model; synthesis tools ignore the pragma comments.
    logic        calib_we, er2_wr_toggle /* verilator public_flat_rw */;
    logic [3:0]  calib_addr;
    logic [23:0] calib_data;
    logic [6:0]  er2_wdata /* verilator public_flat_rw */;
    logic [31:0] dbg_calib_rdata;

    i2s_top #(
        .FORMAT_I2S(FORMAT_I2S),
        .ENABLE_FIFO(1),
        .ENABLE_OS(ENABLE_OS),
        .MCK_PER_BCK(MCK_PER_BCK)
    ) core (
        .mck_i(mck_i), .rst_ni(rst_ni),
        .lrck_i(lrck_i), .bck_i(bck_i), .data_i(data_i),
        .bck2_o(bck2_o), .le2_o(le2_o), .sdo2_o(sdo2_o),
        .bck3_o(bck3_o), .le3_o(le3_o), .sdo3_o(sdo3_o),
        .dbg_stage_left_o(dbg_stage_left),
        .dbg_stage_right_o(dbg_stage_right),
        .dbg_dsp_in_left_o(dbg_dsp_in_left),
        .dbg_dsp_in_right_o(dbg_dsp_in_right),
        .dbg_dsp_left_o(dbg_dsp_left),
        .dbg_dsp_right_o(dbg_dsp_right),
        .dbg_frame_done_o(dbg_frame_done),
        .dbg_dsp_update_o(dbg_dsp_update),
        .dbg_fifo_fill_o(dbg_fifo_fill),
        .dbg_slip_o(dbg_slip),
        .dbg_fifo_valid_o(dbg_fifo_valid),
        .dbg_mute_o(dbg_mute),
        .dbg_rx_frame_done_o(dbg_rx_frame_done),
        .dbg_mck_buf_o(dbg_mck_buf)
`ifdef CALIB_WR_PORTS
        ,
        .calib_we_i(calib_we),
        .calib_addr_i(calib_addr),
        .calib_data_i(calib_data),
        .calib_rdata_o(dbg_calib_rdata)
`endif
    );

    // ER2 calibration write path (jtck -> mck_buf CDC inside the loader).
    jtagg_calib_loader calib_loader (
        .clk_i(dbg_mck_buf),
        .rst_i(!rst_ni),
        .er2_wr_toggle_i(er2_wr_toggle),
        .er2_wdata_i(er2_wdata),
        .we_o(calib_we),
        .addr_o(calib_addr),
        .data_o(calib_data),
        .last_addr_o(),
        .last_data_o()
    );

    // Input jitter/drift monitor (CAPTURE_SRC=3): one sample per input
    // frame, {period_mck_cycles, fifo_fill, mute, valid}.
    logic        jitter_valid;
    logic [31:0] jitter_sample;
    jitter_monitor jitter_inst (
        .mck_i(dbg_mck_buf), .rst_i(!rst_ni),  // DCCA-buffered, not raw pin
        .rx_frame_done_i(dbg_rx_frame_done), .bck_i(bck_i),
        .fifo_fill_i(dbg_fifo_fill), .slip_i(dbg_slip),
        .fifo_valid_i(dbg_fifo_valid),
        .mute_i(dbg_mute),
        .sample_valid_o(jitter_valid), .sample_o(jitter_sample),
        .period_min_o(), .period_max_o(),
        .fill_min_o(), .fill_max_o(), .slip_count_o(), .frame_count_o()
    );

    // Capture strobe/data: register one MCK after the event so the captured
    // word is the post-update stage value.
    logic        sample_valid_r = 1'b0;
    logic [31:0] sample_data_r  = 32'd0;
    wire         strobe = (CAPTURE_SRC == 3) ? jitter_valid :
                          (CAPTURE_SRC == 1) ? dbg_frame_done : dbg_dsp_update;
    wire [31:0]  sample_mux =
        (CAPTURE_SRC == 3) ? jitter_sample :
        (CAPTURE_SRC == 1) ? {dbg_stage_left, dbg_fifo_fill[12:5]} :
        (CAPTURE_SRC == 2) ? {dbg_dsp_in_left, 5'd0, dbg_fifo_valid,
                              dbg_fifo_fill[1:0]} :
                             {dbg_dsp_left, dbg_dsp_right};

    logic strobe_d = 1'b0;
    always_ff @(posedge dbg_mck_buf or negedge rst_ni) begin
        if (!rst_ni) begin
            strobe_d       <= 1'b0;
            sample_valid_r <= 1'b0;
            sample_data_r  <= 32'd0;
        end else begin
            strobe_d       <= strobe;
            sample_valid_r <= strobe_d;
            if (strobe_d)
                sample_data_r <= sample_mux;  // post-update stage value
        end
    end

    wire [31:0] probe0 = {dbg_dsp_left, dbg_dsp_right};
    wire [31:0] probe1 = {dbg_stage_left, dbg_fifo_fill[12:5]};
    wire [31:0] probe2 = {dbg_dsp_in_left, 5'd0, dbg_fifo_valid,
                          dbg_fifo_fill[1:0]};
    wire [31:0] probe3 = {dbg_stage_right, dbg_fifo_fill[12:5]};
    wire [31:0] probe4 = dbg_calib_rdata;

    // Auto arm/trigger so the board needs no extra wiring: arm once after
    // reset release, optionally trigger after AUTO_TRIGGER_SAMPLES samples.
    // No external arm/trigger pins (they were auto-placed, not in pinmap).
    // arm_cnt saturates at 32; 6 bits cover the full counted range.
    logic [5:0]  arm_cnt = 6'd0;
    logic        auto_arm_r = 1'b0;
    // sample_cnt freezes at the auto-trigger; bits above log2(AUTO_TRIGGER_
    // SAMPLES)+1 can no longer toggle, so toggle coverage intentionally
    // excludes this declaration (line/branch still gated).
    /* verilator coverage_off */
    logic [31:0] sample_cnt = 32'd0;
    /* verilator coverage_on */
    logic        auto_trig_r = 1'b0;
    always_ff @(posedge dbg_mck_buf or negedge rst_ni) begin
        if (!rst_ni) begin
            arm_cnt <= 6'd0;
            auto_arm_r <= 1'b0;
            sample_cnt <= 32'd0;
            auto_trig_r <= 1'b0;
        end else begin
            auto_arm_r <= AUTO_ARM && (arm_cnt == 6'd16);
            if (arm_cnt < 6'd32) arm_cnt <= arm_cnt + 6'd1;
            auto_trig_r <= 1'b0;
            if (sample_valid_r) begin
                sample_cnt <= sample_cnt + 32'd1;
                if (AUTO_TRIGGER_SAMPLES > 0 &&
                    sample_cnt == AUTO_TRIGGER_SAMPLES[31:0])
                    auto_trig_r <= 1'b1;
            end
        end
    end

    ecp5_jtagg_ila #(
        .CHANNELS(5),
        .DEPTH(ILA_DEPTH),
        .POST_LEN(ILA_POST),
        .PRE_MIN(ILA_POST)
    ) ila (
        .probes({probe4, probe3, probe2, probe1, probe0}),
        .clk(dbg_mck_buf),
        .reset_n(rst_ni),
        .arm(auto_arm_r),
        .capture_en(1'b1),
        .sample_valid(sample_valid_r),
        .sample_data(sample_data_r),
        .trigger(auto_trig_r),
        .ila_triggered(),
        .ila_frozen(ila_frozen_int),
        .er2_wr_toggle_o(er2_wr_toggle),
        .er2_wdata_o(er2_wdata)
    );

endmodule
