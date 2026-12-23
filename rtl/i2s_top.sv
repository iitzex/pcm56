`timescale 1ns/1ps
// ==============================================================================
// I2S to Dual PCM56 DAC Serial Converter (Hierarchical Pipelined Top-Level)
// SystemVerilog (IEEE 1800-2012) — Yosys-compatible subset.
// Integrates capture, FIFO buffering, oversampling FIR, audio DSP, and TX stages.
// ==============================================================================
/* verilator lint_off UNUSEDPARAM */
module i2s_top #(
    parameter int FORMAT_I2S = 1, // 1: I2S (default), 0: Left-Justified (LJ)
    parameter int INV_BCK    = 0, // 1: Invert bit clock internally, 0: Normal (default)
    parameter int ENABLE_FIFO= 1, // 1: Enable Async BRAM FIFO for Jitter Reduction
    parameter int MCK_PER_BCK= 4, // MCK/BCK ratio: 2=128Fs, 4=256Fs, 8=512Fs
    // 1: 15-tap input-rate inverse-sinc pre-compensator ahead of the
    // half-band FIR (OS2/OS4 coeff set selected by OS_FACTOR; residual
    // -0.012/-0.003 dB at 20 kHz, 44.1k in). Build-time choice for
    // Fs_in<=48k only: no Fs detection, enabling for 88.2/96k input
    // over-boosts ~+0.56 dB. No effect in NOS mode (FIR bypassed).
    // `ifdef INVERSE_SINC makes it the default for Makefile builds.
`ifdef INVERSE_SINC
    parameter int INVERSE_SINC= 1,
`else
    parameter int INVERSE_SINC= 0,
`endif
    // 1 (default): scale inverse-sinc pre-compensator output by
    // -0.75 dB so HF boost never clips (full-band level -0.75 dB);
    // 0: unity gain, near-FS HF peaks saturate in the pre-compensator.
    // `ifdef INVERSE_SINC_NO_HEADROOM selects unity for Makefile builds.
`ifdef INVERSE_SINC_NO_HEADROOM
    parameter int INVERSE_SINC_HEADROOM= 0,
`else
    parameter int INVERSE_SINC_HEADROOM= 1,
`endif
    parameter int FIFO_ADDR_WIDTH= 12, // FIFO depth 2^n frames (12=4096)
    parameter int FIFO_PREFILL= -1, // frames to prefill before unmute (-1=half depth, 0=off)
    parameter int RX_WIDTH    = 24, // input word width (16/20/24), left-justified into 24
    parameter int SLOT_BITS   = 32, // input slot bits (32=64Fs BCK, 24=48Fs)
    // Software-only compensation framework (rtl/calib_regs.sv). All
    // defaults neutral: datapath bit-identical to the pre-calib design.
    parameter int CALIB_INIT_CTRL= 0, // bit0 comp,1 glitch,2 xfade,3 dc
    parameter int CAL_OFF_L_Q8   = 0, // sign-offset preset, Q8.8 LSB16
    parameter int CAL_OFF_R_Q8   = 0,
    parameter int CAL_GLITCH_L_Q8= 0, // zero-crossing pulse preset Q8.8
    parameter int CAL_GLITCH_R_Q8= 0,
    parameter int SLIP_XFADE_LOG2= 2, // >0: enable slip crossfade, 2^n frames (A/B: sim/slip_xfade_ab.py)
    parameter int DC_BLOCK       = 0, // 1: enable DC blocker at reset
    parameter int NS2_HPDF       = 1, // 1: soft 2nd-order NS + HPDF dither (default; +1..2.5dB SINAD model)
    // Oversampling factor: 0 = legacy (ENABLE_OS ? 2 : 1), 1 = NOS,
    // 2 = OS2, 4 = OS4 (A127 + 23-tap stage-2, four 16-BCK windows at
    // the same 64Fs BCK, DAC latch rate 4*Fs_in). OS4 requires
    // ENABLE_FIFO=1 (clean-clock timing) and MCK_PER_BCK>=4 (MCK>=256Fs;
    // 128Fs cannot schedule the stage-1 MAC), and is a build-time choice
    // for Fs_in<=48k only (DAC<=192k): there is no Fs detection in RTL,
    // use OS2 for 88.2/96k sources and NOS for 176.4/192k. INVERSE_SINC
    // (pre-compensator) works in both OS2 and OS4 with per-latch-rate
    // coefficient sets; like OS4 it is Fs_in<=48k only.
    // `ifdef OS4 makes OS4 the parameter default for Makefile builds.
`ifdef OS4
    parameter int OS_FACTOR  = 4,
`else
    parameter int OS_FACTOR  = 0,
`endif
    parameter int OS4_LE_LOW2= 0, // OS4: LE low 2 BCK instead of 1 (A/B)
`ifdef ENABLE_OS
    parameter int ENABLE_OS  = 1
`else
    parameter int ENABLE_OS  = 0
`endif
) (
    input  logic mck_i,
    input  logic rst_ni,
    
    // I2S Input Interface
    input  logic lrck_i,
    input  logic bck_i,
    input  logic data_i,
    
    // Left Channel PCM56 Interface (CH2)
    output logic bck2_o,
    output logic le2_o,
    output logic sdo2_o,
    
    // Right Channel PCM56 Interface (CH3)
    output logic bck3_o,
    output logic le3_o,
    output logic sdo3_o,

    // Debug taps for ILA capture (leave unconnected in normal builds)
    output logic [23:0] dbg_stage_left_o,
    output logic [23:0] dbg_stage_right_o,
    output logic [23:0] dbg_dsp_in_left_o,
    output logic [23:0] dbg_dsp_in_right_o,
    output logic [15:0] dbg_dsp_left_o,
    output logic [15:0] dbg_dsp_right_o,
    output logic        dbg_frame_done_o,
    output logic        dbg_dsp_update_o,
    output logic [FIFO_ADDR_WIDTH:0] dbg_fifo_fill_o,
    output logic        dbg_slip_o,
    output logic        dbg_fifo_valid_o,
    output logic        dbg_mute_o,
    output logic        dbg_rx_frame_done_o,
    output logic        dbg_mck_buf_o
`ifdef CALIB_WR_PORTS
    // Optional runtime calibration write/readback port, enabled only in
    // HIL/JTAGG builds. Plain bitstreams leave we_i tied 0 and add no IO.
    ,
    input  logic        calib_we_i,
    input  logic [3:0]  calib_addr_i,
    input  logic [23:0] calib_data_i,
    output logic [31:0] calib_rdata_o
`endif
);

    localparam logic USE_FIFO = (ENABLE_FIFO != 0);
    localparam int OS_FACTOR_EFF = (OS_FACTOR == 0) ?
                                   (ENABLE_OS ? 2 : 1) : OS_FACTOR;
    localparam logic USE_OS   = (OS_FACTOR_EFF >= 2);
    localparam logic USE_OS4  = (OS_FACTOR_EFF == 4);
    // FIFO sizing / watermarks (Tier 0, 2026-12-22): depth 4096 default,
    // prefill to half depth so drift margin is symmetric (~46 ms at
    // 44.1 kHz; ~39 min to a watermark at 20 ppm). Single-slip drop at
    // 3/4 depth and repeat at 1/4 depth, each re-armed only after fill
    // crosses back past the watermark, so slip rate tracks drift rate
    // instead of bursting. Gross overfill (>=15/16) bulk-recenters
    // under mute; clock loss / long digital silence drain + re-prime.
    // FIFO_PREFILL=0 keeps legacy behaviour (no centering, watermark
    // repeat/drop at almost_empty/almost_full) for test configurations.
    localparam int FIFO_DEPTH = 1 << FIFO_ADDR_WIDTH;
    localparam int FIFO_CENTER = FIFO_DEPTH / 2;
    localparam int FIFO_PREFILL_EFF = (FIFO_PREFILL < 0) ? FIFO_CENTER
                                                          : FIFO_PREFILL;
    localparam logic FIFO_CENTERED = (FIFO_PREFILL_EFF != 0);
    localparam int FIFO_HI_WM = FIFO_DEPTH * 3 / 4;
    localparam int FIFO_LO_WM = FIFO_DEPTH / 4;
    localparam int FIFO_GROSS_HI = FIFO_DEPTH * 15 / 16;

    // Unsupported combinations fail elaboration rather than silently
    // falling back: OS4 timing (stage-2 triggers, four dsp_update
    // phases, transmitter windows) is decoded from the clean-clock
    // bit_cnt, so it needs the FIFO; at MCK_PER_BCK=2 (128Fs) the
    // stage-1 phase-0 MAC (~65 MCK) overruns the half frame (64 MCK)
    // and the bit_cnt-32 stage-2 trigger would capture a stale sample.
    generate
        if (OS_FACTOR_EFF != 1 && OS_FACTOR_EFF != 2 &&
            OS_FACTOR_EFF != 4) begin : gen_os_factor_guard
            os_factor_must_be_1_2_or_4 u_guard ();
        end
        if (USE_OS4 && !ENABLE_FIFO) begin : gen_os4_fifo_guard
            os4_requires_enable_fifo u_guard ();
        end
        if (USE_OS4 && MCK_PER_BCK < 4) begin : gen_os4_mck_guard
            os4_requires_mck_per_bck_ge_4 u_guard ();
        end
    endgenerate

    // --------------------------------------------------------------------------
    // 1. Reset & Clock Domain Synchronization
    // --------------------------------------------------------------------------
    logic rst_internal;
    logic rst_mck;
    
    logic mck_buf;  // DCCA-buffered MCK (declared early for port connections)
    
    reset_sync reset_gen_inst (
        .bck_i(bck_i),
        .mck_i(mck_buf),
        .rst_ni(rst_ni),
        .rst_internal(rst_internal),
        .rst_mck(rst_mck)
    );

    logic lrck_sync1;
    logic data_sync1;
    
    input_sync input_sync_inst (
        .clk_i(bck_i),
        .rst_i(rst_internal),
        .lrck_i(lrck_i),
        .data_i(data_i),
        .lrck_sync_o(lrck_sync1),
        .data_sync_o(data_sync1)
    );

    // --------------------------------------------------------------------------
    // Submodule Interconnect Logic Signals
    // --------------------------------------------------------------------------
    logic [23:0] rx_left_data;
    logic [23:0] rx_right_data;
    logic        rx_frame_done;
    logic [5:0]  rx_bit_cnt;
    logic        rx_lrck_d;

    logic [15:0] dsp_left_data;
    logic [15:0] dsp_right_data;

    // --------------------------------------------------------------------------
    // Module Instantiations
    // --------------------------------------------------------------------------
    // 2. Audio Capture Module (Stage 0 - Parametric 24-bit Capture)
    logic [RX_WIDTH-1:0] rx_left_raw;
    logic [RX_WIDTH-1:0] rx_right_raw;
    assign rx_left_data  = rx_left_raw << (24 - RX_WIDTH);
    assign rx_right_data = rx_right_raw << (24 - RX_WIDTH);

    i2s_receiver #(
        .FORMAT_I2S(FORMAT_I2S),
        .WIDTH(RX_WIDTH),
        .SLOT_BITS(SLOT_BITS)
    ) receiver_inst (
        .bck_i(bck_i),
        .rst_i(rst_internal),
        .lrck_i(lrck_sync1),
        .data_i(data_sync1),
        .left_data_o(rx_left_raw),
        .right_data_o(rx_right_raw),
        .frame_done_o(rx_frame_done),
        .bit_cnt_o(rx_bit_cnt),
        .lrck_d_o(rx_lrck_d)
    );

    // 3. Local Timing Generator (Clean Domain)
    logic       clean_bck;
    logic       clean_bck_pos_ce;
    logic       clean_bck_neg_ce;
    logic [5:0] clean_bit_cnt;
    logic       clean_lrck;
    logic       clean_lrck_d;
    logic       clean_frame_done;

    timing_gen #(.MCK_PER_BCK(MCK_PER_BCK)) timing_gen_inst (
        .mck_i(mck_buf),
        .rst_mck_i(rst_mck),
        .clean_bck_o(clean_bck),
        .clean_bck_pos_ce_o(clean_bck_pos_ce),
        .clean_bck_neg_ce_o(clean_bck_neg_ce),
        .clean_bit_cnt_o(clean_bit_cnt),
        .clean_lrck_o(clean_lrck),
        .clean_lrck_d_o(clean_lrck_d),
        .clean_frame_done_o(clean_frame_done)
    );

    // --------------------------------------------------------------------------
    // Low-Jitter MCK Global Clock Buffer (DCCA)
    // --------------------------------------------------------------------------
`ifdef SYNTHESIS
    DCCA dcca_mck (
        .CLKI(mck_i),
        .CE(1'b1),
        .CLKO(mck_buf)
    );
`else
    assign mck_buf = mck_i;
`endif

    // --------------------------------------------------------------------------
    // FIR runs on mck_buf: the 127-tap phase-0 MAC bursts at MCK rate for
    // ~65 cycles after frame arrival, then stays quiet (see
    // rtl/oversampler_fir.sv). Output BCK/SDO/LE are ODDR-reclocked from
    // mck_buf, so MAC switching does not modulate the serial edges.
    // --------------------------------------------------------------------------

    // 4. Asynchronous BRAM FIFO (Elastic Buffer for Jitter Isolation)
    logic [47:0] fifo_din;
    assign fifo_din = {rx_left_data, rx_right_data};
    
    logic [47:0] fifo_dout;
    logic        fifo_empty;
    logic        fifo_full;
    logic        fifo_almost_full;
    logic        fifo_almost_empty;
    logic [FIFO_ADDR_WIDTH:0] fifo_rd_fill;
    
    logic        fifo_af_s1, fifo_af_s2;
    logic        fifo_ae_s1, fifo_ae_s2;
    
    logic        fifo_drop;
    logic        fifo_repeat;
    
    logic        fifo_wr_en;
    assign fifo_wr_en = USE_FIFO ? (rx_frame_done && !fifo_full) : 1'b0;
    
    // fifo_drop is an EXTRA mid-frame read (see recentering below): it
    // discards one FIFO word so the fill level actually decreases, while the
    // normal frame_done read stays valid. (Invalidating the normal read
    // instead would leave the fill unchanged and mute the output for as long
    // as almost_full stays asserted.)
    // Prefill: hold output muted (and don't drain) until the FIFO first
    // reaches FIFO_PREFILL frames, so playback starts from a centered
    // buffer instead of repeating frames at startup. 0 disables.
    logic        mute_active = 1'b1;
    // Digital-silence detector (BCK domain count, level synced to MCK):
    // >=2048 consecutive all-zero input frames while fill is off-center
    // requests a drain + re-prime, so a track gap re-centers the buffer
    // for free (output is silent anyway; mute covers the drain).
    logic [11:0] silence_cnt = 12'd0;
    always_ff @(posedge bck_i or posedge rst_internal) begin
        if (rst_internal)
            silence_cnt <= 12'd0;
        else if (rx_frame_done) begin
            if (rx_left_data == 24'd0 && rx_right_data == 24'd0) begin
                if (silence_cnt < 12'd2048) silence_cnt <= silence_cnt + 12'd1;
            end else
                silence_cnt <= 12'd0;
        end
    end
    logic [1:0] silence_sync = 2'd0;
    always_ff @(posedge mck_buf or posedge rst_mck) begin
        if (rst_mck) silence_sync <= 2'd0;
        else silence_sync <= {silence_sync[0], (silence_cnt >= 12'd2048)};
    end
    // Only when the re-prime target (FIFO_PREFILL_EFF) itself lies inside
    // the center band: with an off-center prefill the drain+re-prime
    // would land outside the band and retrigger forever under silence
    // (found by sim/tier0 random sweep, prefill 64/190 at depth 256).
    localparam logic SILENCE_RECENTER_OK =
        (FIFO_PREFILL_EFF >= FIFO_CENTER - FIFO_CENTER/8) &&
        (FIFO_PREFILL_EFF <= FIFO_CENTER + FIFO_CENTER/8);
    wire silence_recenter_req = SILENCE_RECENTER_OK && silence_sync[1] &&
        ((fifo_rd_fill > (FIFO_CENTER + FIFO_CENTER/8)) ||
         (fifo_rd_fill < (FIFO_CENTER - FIFO_CENTER/8)));
    logic        fifo_primed = (FIFO_PREFILL_EFF == 0);
    logic        fifo_recenter = 1'b0; // mute + drain (gross/clock-loss/silence)
    logic        fifo_recenter_all = 1'b0; // drain to empty, then re-prime
    always_ff @(posedge mck_buf or posedge rst_mck) begin
        if (rst_mck) begin
            fifo_primed <= (FIFO_PREFILL_EFF == 0);
            fifo_recenter <= 1'b0;
            fifo_recenter_all <= 1'b0;
        end else if (fifo_recenter) begin
            if (fifo_recenter_all ? fifo_empty
                                  : (fifo_rd_fill <= FIFO_CENTER[FIFO_ADDR_WIDTH:0])) begin
                fifo_recenter <= 1'b0;
                fifo_recenter_all <= 1'b0;
                if (fifo_recenter_all)
                    fifo_primed <= 1'b0; // refill to center before unmute
            end
        end else if (!fifo_primed &&
                     fifo_rd_fill >= FIFO_PREFILL_EFF[FIFO_ADDR_WIDTH:0]) begin
            fifo_primed <= 1'b1;
        end else if (USE_FIFO && FIFO_CENTERED && fifo_primed &&
                     (mute_active || silence_recenter_req)) begin
            fifo_recenter <= 1'b1;
            fifo_recenter_all <= 1'b1;
        end else if (USE_FIFO && FIFO_CENTERED && fifo_primed &&
                     fifo_rd_fill >= FIFO_GROSS_HI[FIFO_ADDR_WIDTH:0]) begin
            fifo_recenter <= 1'b1;
            fifo_recenter_all <= 1'b0;
        end
    end

    // Clock-loss watchdog: toggle on each received frame (BCK domain),
    // synchronize to MCK, mute if no frame arrives for MUTE_TIMEOUT_MCK
    // MCK cycles (default 4096 = 16 frames at 256Fs). Covers BCK/LRCK loss
    // and a stopped source; output goes to digital zero instead of
    // repeating the last FIFO word forever.
    localparam int MUTE_TIMEOUT_MCK = 4096;
    logic frame_toggle = 1'b0;
    always_ff @(posedge bck_i or posedge rst_internal) begin
        if (rst_internal) frame_toggle <= 1'b0;
        else if (rx_frame_done) frame_toggle <= ~frame_toggle;
    end
    logic [2:0] frame_sync = 3'd0;
    logic [12:0] mute_cnt = 13'd0;
    always_ff @(posedge mck_buf or posedge rst_mck) begin
        if (rst_mck) begin
            frame_sync  <= 3'd0;
            mute_cnt    <= 13'd0;
            mute_active <= 1'b1;
        end else begin
            frame_sync <= {frame_sync[1:0], frame_toggle};
            if (frame_sync[2] != frame_sync[1]) begin
                mute_cnt    <= 13'd0;
                mute_active <= 1'b0;
            end else if (mute_cnt < MUTE_TIMEOUT_MCK[12:0]) begin
                mute_cnt <= mute_cnt + 13'd1;
            end else begin
                mute_active <= 1'b1;
            end
        end
    end

    logic        fifo_rd_en;
    assign fifo_rd_en = USE_FIFO ? ((fifo_recenter && !fifo_empty) ||
                                    (fifo_primed && !fifo_recenter &&
                                     ((clean_frame_done && !fifo_empty && !fifo_repeat)
                                      || fifo_drop))) : 1'b0;

    logic        fifo_output_valid = 1'b0;

    always_ff @(posedge mck_buf or posedge rst_mck) begin
        if (rst_mck) begin
            fifo_output_valid <= 1'b0;
        end else if (clean_frame_done) begin
            if (!fifo_primed || fifo_recenter)
                fifo_output_valid <= 1'b0;
            else if (fifo_repeat)
                fifo_output_valid <= 1'b1;
            else
                fifo_output_valid <= !fifo_empty;
        end
    end
    
    async_fifo #(
        .DATA_WIDTH(48),
        .ADDR_WIDTH(FIFO_ADDR_WIDTH)
    ) jitter_fifo (
        .wr_clk(bck_i),
        .wr_rst(rst_internal),
        .wr_en(fifo_wr_en),
        .din(fifo_din),
        .full(fifo_full),
        .almost_full(fifo_almost_full),
        
        .rd_clk(mck_buf),
        .rd_rst(rst_mck),
        .rd_en(fifo_rd_en),
        .dout(fifo_dout),
        .empty(fifo_empty),
        .almost_empty(fifo_almost_empty),
        .rd_fill_o(fifo_rd_fill)
    );

    // --------------------------------------------------------------------------
    // 4a. FIFO Fill-Level Recentering (Read-Domain Watermark Monitoring)
    // --------------------------------------------------------------------------
    always_ff @(posedge mck_buf or posedge rst_mck) begin
        if (rst_mck) begin
            fifo_af_s1 <= 1'b0;
            fifo_af_s2 <= 1'b0;
            fifo_ae_s1 <= 1'b0;
            fifo_ae_s2 <= 1'b0;
        end else begin
            fifo_af_s1 <= fifo_almost_full;
            fifo_af_s2 <= fifo_af_s1;
            fifo_ae_s1 <= fifo_almost_empty;
            fifo_ae_s2 <= fifo_ae_s1;
        end
    end

    // Single-slip drop/repeat (centered mode): one extra mid-frame read
    // (drop, bit_cnt 32) or one repeated frame when fill crosses the
    // 3/4 / 1/4 watermark, then a 4-frame cooldown before re-arming.
    // Slip rate therefore tracks drift rate (max 1 slip / 4 frames =
    // 250k ppm, far above any real clock offset) with no burst
    // recentering in normal operation; an overshoot past the watermark
    // (burst input) still walks back one slip per cooldown instead of
    // sticking disarmed. Bulk drain under mute is only for gross
    // transients, clock loss and digital silence, above.
    // Legacy mode (FIFO_PREFILL=0): rate-limited drop at almost_full
    // with hysteresis to half depth, repeat at almost_empty, as before.
    logic       fifo_drop_active = 1'b0;
    logic [3:0] fifo_drop_div    = 4'd0;
    logic [2:0] drop_cool    = 3'd0;
    logic [2:0] repeat_cool  = 3'd0;
    wire        drop_armed   = (drop_cool == 3'd0);
    wire        repeat_armed = (repeat_cool == 3'd0);

    always_ff @(posedge mck_buf or posedge rst_mck) begin
        if (rst_mck) begin
            fifo_drop_active <= 1'b0;
            fifo_drop_div    <= 4'd0;
            drop_cool        <= 3'd0;
            repeat_cool      <= 3'd0;
        end else begin
            if (fifo_drop && FIFO_CENTERED)
                drop_cool <= 3'd4;
            else if (clean_frame_done && drop_cool != 3'd0)
                drop_cool <= drop_cool - 3'd1;
            if (fifo_repeat && FIFO_CENTERED)
                repeat_cool <= 3'd1; // repeat loses no data; 0.5x input needs 1/2
            else if (clean_frame_done && repeat_cool != 3'd0)
                repeat_cool <= repeat_cool - 3'd1;
            if (clean_frame_done) begin
                fifo_drop_div <= fifo_drop_div + 4'd1;
                if (fifo_af_s2)
                    fifo_drop_active <= 1'b1;
                else if (fifo_rd_fill <= FIFO_CENTER[FIFO_ADDR_WIDTH:0])
                    fifo_drop_active <= 1'b0;
            end
        end
    end

    assign fifo_drop   = USE_FIFO && fifo_primed && !fifo_recenter &&
                         !fifo_empty && clean_bck_pos_ce &&
                         (clean_bit_cnt == 6'd32) &&
                         (FIFO_CENTERED ?
                            (drop_armed &&
                             fifo_rd_fill >= FIFO_HI_WM[FIFO_ADDR_WIDTH:0]) :
                            (fifo_drop_active && fifo_drop_div == 4'd0));
    assign fifo_repeat = USE_FIFO && fifo_primed && !fifo_recenter &&
                         clean_frame_done &&
                         (FIFO_CENTERED ?
                            (repeat_armed &&
                             fifo_rd_fill <= FIFO_LO_WM[FIFO_ADDR_WIDTH:0]) :
                            (!fifo_af_s2 && fifo_ae_s2));

    logic        active_rst;
    logic        stage_clk;
    logic        stage_pos_ce;
    logic        stage_neg_ce;
    logic        stage_bck;
    logic        stage_lrck_d;
    logic [5:0]  stage_bit_cnt;
    logic [23:0] stage_left_in;
    logic [23:0] stage_right_in;
    logic        stage_frame_done;
    logic        stage_frame_done_fir;

    generate
        if (ENABLE_FIFO) begin : gen_fifo_mode
            assign active_rst       = rst_mck;
            assign stage_clk        = mck_buf;
            assign stage_pos_ce     = clean_bck_pos_ce;
            assign stage_neg_ce     = clean_bck_neg_ce;
            assign stage_bck        = clean_bck;
            assign stage_lrck_d     = clean_lrck_d;
            assign stage_bit_cnt    = clean_bit_cnt;
            assign stage_left_in    = fifo_dout[47:24];
            assign stage_right_in   = fifo_dout[23:0];
            assign stage_frame_done = clean_frame_done && fifo_output_valid;

            // Registered frame_done: held during bit_cnt 0, FIR edge-detects it
            always_ff @(posedge mck_buf or posedge rst_mck) begin
                if (rst_mck) stage_frame_done_fir <= 1'b0;
                else if (clean_bck_pos_ce) stage_frame_done_fir <= stage_frame_done;
            end
        end else begin : gen_nofifo_mode
            assign active_rst       = rst_internal;
            assign stage_clk        = bck_i;
            assign stage_pos_ce     = 1'b1;
            assign stage_neg_ce     = 1'b1;
            assign stage_bck        = bck_i;
            assign stage_lrck_d     = rx_lrck_d;
            assign stage_bit_cnt    = rx_bit_cnt;
            assign stage_left_in    = rx_left_data;
            assign stage_right_in   = rx_right_data;
            assign stage_frame_done = rx_frame_done;
            assign stage_frame_done_fir = rx_frame_done;
        end
    endgenerate

    // --------------------------------------------------------------------------
    // 4b. Calibration registers + software-only input conditioning
    // (DC blocker -> slip crossfade; both bypass-exact when disabled)
    // --------------------------------------------------------------------------
    localparam int CALIB_CTRL_INIT =
        CALIB_INIT_CTRL | (SLIP_XFADE_LOG2 != 0 ? 4 : 0) |
        (DC_BLOCK != 0 ? 8 : 0);

    logic        cal_comp_en, cal_glitch_en, cal_xfade_en, cal_dc_en;
    logic signed [15:0] cal_off_l, cal_off_r;
    logic signed [15:0] cal_gain_pos_l, cal_gain_neg_l;
    logic signed [15:0] cal_gain_pos_r, cal_gain_neg_r;
    logic signed [15:0] cal_glitch_l, cal_glitch_r;
    logic [8:0]  cal_dither_scale, cal_ns_coeff;
    logic [2:0]  cal_xfade_log2;
    logic [4:0]  cal_dc_shift;
    logic        cal_ns2_en;

    calib_regs #(
        .INIT_CTRL(CALIB_CTRL_INIT),
        .INIT_OFF_L(CAL_OFF_L_Q8),
        .INIT_OFF_R(CAL_OFF_R_Q8),
        .INIT_GLITCH_L(CAL_GLITCH_L_Q8),
        .INIT_GLITCH_R(CAL_GLITCH_R_Q8),
        .INIT_XFADE_LOG2(SLIP_XFADE_LOG2),
        .INIT_NS2(NS2_HPDF)
`ifdef CALIB_WR_PORTS
        // HIL keeps the DSP budget below the LFE5U-25F's 28 MULT18X18D:
        // gain terms and the 1st-order ns_coeff are elaboration constants;
        // all other calibration registers (incl. dither_scale) stay writable.
        ,.SUPPORT_GAIN_WR(0)
        ,.SUPPORT_NS_COEFF_WR(0)
`endif
    ) calib_inst (
        .clk_i(stage_clk),
        .rst_i(active_rst),
`ifdef CALIB_WR_PORTS
        .we_i(calib_we_i),
        .addr_i(calib_addr_i),
        .data_i(calib_data_i),
        .rd_addr_i(calib_addr_i),
        .rdata_o(calib_rdata_o),
`else
        .we_i(1'b0),
        .addr_i(4'd0),
        .data_i(24'd0),
        .rd_addr_i(4'd0),
        .rdata_o(),
`endif
        .comp_en_o(cal_comp_en),
        .glitch_en_o(cal_glitch_en),
        .xfade_en_o(cal_xfade_en),
        .dc_en_o(cal_dc_en),
        .off_l_o(cal_off_l),
        .off_r_o(cal_off_r),
        .gain_pos_l_o(cal_gain_pos_l),
        .gain_neg_l_o(cal_gain_neg_l),
        .gain_pos_r_o(cal_gain_pos_r),
        .gain_neg_r_o(cal_gain_neg_r),
        .glitch_l_o(cal_glitch_l),
        .glitch_r_o(cal_glitch_r),
        .dither_scale_o(cal_dither_scale),
        .ns_coeff_o(cal_ns_coeff),
        .xfade_log2_o(cal_xfade_log2),
        .dc_shift_o(cal_dc_shift),
        .ns2_en_o(cal_ns2_en)
    );

    // Slip event for crossfade: repeat/drop are known at the end of the
    // frame before the jump, so register slip_next at clean_frame_done and
    // present it during the slipped frame. The conditioning state update
    // pulse (cond_update) is placed at bit_cnt 0 pos_ce, after the FIR has
    // sampled the combinational conditioned input (frame_trigger cycle)
    // and before NOS samples the registered copy at frame end.
    logic drop_pending = 1'b0;
    logic slip_next = 1'b0;
    wire cond_update = USE_FIFO ?
        (clean_bck_pos_ce && (clean_bit_cnt == 6'd0) && fifo_output_valid) :
        rx_frame_done;
    always_ff @(posedge mck_buf or posedge rst_mck) begin
        if (rst_mck) begin
            drop_pending <= 1'b0;
            slip_next    <= 1'b0;
        end else begin
            if (fifo_drop)
                drop_pending <= 1'b1;
            else if (clean_frame_done)
                drop_pending <= 1'b0;
            if (clean_frame_done)
                slip_next <= fifo_repeat || drop_pending;
            else if (cond_update)
                slip_next <= 1'b0;
        end
    end
    wire slip_event = USE_FIFO && slip_next;

    logic [23:0] dc_left, dc_right;
    dc_block dc_block_inst (
        .clk_i(stage_clk),
        .rst_i(active_rst),
        .update_i(cond_update),
        .en_i(cal_dc_en),
        .shift_i(cal_dc_shift),
        .left_data_i(stage_left_in),
        .right_data_i(stage_right_in),
        .left_data_o(dc_left),
        .right_data_o(dc_right)
    );

    logic [23:0] cond_left, cond_right;
    slip_xfade slip_xfade_inst (
        .clk_i(stage_clk),
        .rst_i(active_rst),
        .update_i(cond_update),
        .slip_i(slip_event),
        .en_i(cal_xfade_en),
        .log2_len_i(cal_xfade_log2),
        .left_data_i(dc_left),
        .right_data_i(dc_right),
        .left_data_o(cond_left),
        .right_data_o(cond_right)
    );

    // slip_xfade output is registered at cond_update, so both FIR and
    // NOS paths consume the same one-frame-delayed conditioned stream.
    wire [23:0] cond_nos_left  = cond_left;
    wire [23:0] cond_nos_right = cond_right;

    // 5. 2x Oversampling FIR Module (Stage 0.5 - 127-Tap Half-Band)
    // MCK-rate MAC burst after frame arrival, quiet for the rest of frame
    logic [23:0] os_left_data;
    logic [23:0] os_right_data;

    oversampler_fir #(
        .WIDTH(24),
        .INVERSE_SINC(INVERSE_SINC),
        .PRECOMP_OS4(USE_OS4 ? 1 : 0),
        .PRECOMP_HEADROOM(INVERSE_SINC_HEADROOM)
    ) oversampler_inst (
        .clk_i(mck_buf),
        .rst_i(active_rst),
        .clk_en_i(1'b1),
        .frame_done_i(stage_frame_done_fir),
        .bit_cnt_i(stage_bit_cnt),
        .left_data_i(cond_left),
        .right_data_i(cond_right),
        .left_data_o(os_left_data),
        .right_data_o(os_right_data)
    );

    // 5b. OS4 second stage (23-tap half-band, 2Fs -> 4Fs). Only
    // instantiated in OS4 builds, so OS2/NOS synthesis is unchanged.
    //
    // Scheduling (clean-clock bit_cnt, pos_ce = BCK rising-edge CE):
    // stage-1 presents phase1 during bit_cnt 0.. and phase0 from
    // ~bit_cnt 16 (256Fs; MAC done ~65 MCK after frame arrival), so
    // stage-2 triggers at bit_cnt 0 and 32 pos_ce capture phase1 then
    // phase0, in stream order. Per trigger the raw stage-2 output is
    // phase1 (pure delay, at the trigger edge) then phase0 (MAC result
    // ~13 MCK later) -- but stream order is phase0 then phase1 (same
    // convention as stage 1: y[2m]=phase0, y[2m+1]=phase1). The phase1
    // sample is therefore held here and muxed into the DSP one slot
    // later, giving dsp_update slots (bit_cnt 1/17/33/49):
    //   1: held phase1 of trigger-32 (prev frame), 17: phase0 of
    //   trigger-0, 33: held phase1 of trigger-0, 49: phase0 of
    //   trigger-32 -- a rotation of the correct stream order, which
    //   the transmitter windows (load at negedge bit_cnt 1/17/33/49,
    //   i.e. one slot after dsp_update) rotate back.
    // MAC budget: stage-1 64 + stage-2 2x12 = 88 steps/frame of 256
    // MCK (512Fs: of 512); stage-2 bursts overlap the stage-1 burst
    // after trigger-0, but BCK/SDO/LE are ODDR-reclocked from mck_buf.
    logic [23:0] os4_left_data;
    logic [23:0] os4_right_data;
    logic [23:0] os4_held_left  = '0;
    logic [23:0] os4_held_right = '0;
    generate
        if (USE_OS4) begin : gen_os4_stage2
            oversampler2_fir #(.WIDTH(24)) oversampler2_inst (
                .clk_i(mck_buf),
                .rst_i(active_rst),
                .trigger_i(stage_pos_ce &&
                           (stage_bit_cnt == 6'd0 ||
                            stage_bit_cnt == 6'd32)),
                .left_data_i(os_left_data),
                .right_data_i(os_right_data),
                .left_data_o(os4_left_data),
                .right_data_o(os4_right_data)
            );
            // Capture phase1 one BCK after each trigger (stable since
            // the trigger edge); the dsp_update at the same bit_cnt
            // still reads the previous held value (nonblocking).
            always_ff @(posedge mck_buf or posedge active_rst) begin
                if (active_rst) begin
                    os4_held_left  <= '0;
                    os4_held_right <= '0;
                end else if (stage_pos_ce &&
                             (stage_bit_cnt == 6'd1 ||
                              stage_bit_cnt == 6'd33)) begin
                    os4_held_left  <= os4_left_data;
                    os4_held_right <= os4_right_data;
                end
            end
        end else begin : gen_no_os4_stage2
            assign os4_left_data  = '0;
            assign os4_right_data = '0;
        end
    endgenerate
    // At dsp_update bit_cnt 17/49 the stage-2 output register holds
    // phase0; at 1/33 the held register holds the matching phase1.
    wire os4_use_held = (stage_bit_cnt == 6'd1 ||
                         stage_bit_cnt == 6'd33);
    wire [23:0] os4_mux_left  = os4_use_held ? os4_held_left
                                             : os4_left_data;
    wire [23:0] os4_mux_right = os4_use_held ? os4_held_right
                                             : os4_right_data;

    // DSP Path Multiplexing
    // dsp_update at bit_cnt==1 (Phase1) and bit_cnt==33 (Phase0) for 2x OS;
    // four phases 1/17/33/49 for OS4, so the TPDF + 1st-order NS in
    // audio_dsp runs at the 4Fs latch rate (176.4k at 44.1k in). Note:
    // a glitch-comp pulse of a given Q8.8 height has half the area per
    // sample at OS4 vs OS2; its coefficient would need ~2x for the same
    // analog cancellation. Sign-offset comp is rate-independent.
    logic [23:0] dsp_in_left;
    logic [23:0] dsp_in_right;
    logic        dsp_update;

    // Mute (digital zero into DSP) until FIFO prefill completes or when
    // the input clock/source is lost.
    wire mute_now = (USE_FIFO && (!fifo_primed || fifo_recenter)) || mute_active;
    assign dsp_in_left  = mute_now ? 24'd0 :
                          USE_OS4 ? os4_mux_left :
                          USE_OS ? os_left_data  : cond_nos_left;
    assign dsp_in_right = mute_now ? 24'd0 :
                          USE_OS4 ? os4_mux_right :
                          USE_OS ? os_right_data : cond_nos_right;
    assign dsp_update   = USE_OS4 ? (stage_pos_ce &&
                                     (stage_bit_cnt == 6'd1 ||
                                      stage_bit_cnt == 6'd17 ||
                                      stage_bit_cnt == 6'd33 ||
                                      stage_bit_cnt == 6'd49)) :
                          USE_OS ? (stage_pos_ce && (stage_bit_cnt == 6'd1 || stage_bit_cnt == 6'd33)) : stage_frame_done;

    // 6. Audio DSP Pipeline Core (Stage 1 - Parametric 24-bit to 16-bit)
    audio_dsp #(
        .IN_WIDTH(24),
        .OUT_WIDTH(16)
    ) dsp_inst (
        .clk_i(stage_clk),
        .rst_i(active_rst),
        .dsp_update_i(dsp_update),
        .left_data_i(dsp_in_left),
        .right_data_i(dsp_in_right),
        .comp_en_i(cal_comp_en),
        .glitch_en_i(cal_glitch_en),
        .off_l_i(cal_off_l),
        .off_r_i(cal_off_r),
        .gain_pos_l_i(cal_gain_pos_l),
        .gain_neg_l_i(cal_gain_neg_l),
        .gain_pos_r_i(cal_gain_pos_r),
        .gain_neg_r_i(cal_gain_neg_r),
        .glitch_l_i(cal_glitch_l),
        .glitch_r_i(cal_glitch_r),
        .dither_scale_i(cal_dither_scale),
        .ns_coeff_i(cal_ns_coeff),
        .ns2_en_i(cal_ns2_en),
        .left_data_o(dsp_left_data),
        .right_data_o(dsp_right_data)
    );

    logic sdo2_int, le2_int, sdo3_int, le3_int;

    // 7. Serial Transmitter Module (Stage 2 - Parametric 16-bit)
    pcm56_transmitter #(
        .FORMAT_I2S(FORMAT_I2S),
        .ENABLE_OS(ENABLE_OS),
        .OS_FACTOR(OS_FACTOR_EFF),
        .OS4_LE_LOW2(OS4_LE_LOW2),
        .WIDTH(16),
        .USE_CLOCK_ENABLE(ENABLE_FIFO)
    ) transmitter_inst (
        .clk_i(stage_clk),
        .rst_i(active_rst),
        .shift_ce_i(stage_neg_ce),
        .left_data_i(dsp_left_data),
        .right_data_i(dsp_right_data),
        .bit_cnt_i(stage_bit_cnt),
        .lrck_d_i(stage_lrck_d),
        .sdo2_o(sdo2_int),
        .le2_o(le2_int),
        .sdo3_o(sdo3_int),
        .le3_o(le3_int)
    );

    // --------------------------------------------------------------------------
    // Low-Jitter Output Reclocking via ODDRX1F Primitives
    //
    // Jitter architecture: in FIFO mode every DAC-facing edge (BCK, SDO, LE)
    // is produced by an IO ODDR clocked directly by mck_buf, so edge timing
    // is set by the MCK oscillator + ODDR, not by fabric routing delay.
    // Previously BCK went fabric divider -> DCCA -> ODDR SCLK, and SDO/LE
    // were plain fabric registers whose output delay varies with routing
    // and PVT. The ODDR D inputs are registered one MCK ahead (lookahead
    // for BCK) so BCK edges stay coincident with clean_bck edges; SDO/LE
    // transitions land one MCK after the internal negedge-CE update, which
    // centers data in the BCK period (setup = MCK_PER_BCK/2-1 MCK cycles
    // before the next BCK posedge; 1 cycle = ~88 ns at 44.1 kHz/256Fs).
    // In no-FIFO mode the source BCK is passed through (jitter = source).
    // --------------------------------------------------------------------------
    assign dbg_stage_left_o  = stage_left_in;
    assign dbg_stage_right_o = stage_right_in;
    assign dbg_dsp_in_left_o  = dsp_in_left;
    assign dbg_dsp_in_right_o = dsp_in_right;
    assign dbg_dsp_left_o    = dsp_left_data;
    assign dbg_dsp_right_o   = dsp_right_data;
    assign dbg_frame_done_o  = stage_frame_done_fir;
    assign dbg_dsp_update_o  = dsp_update;
    assign dbg_fifo_fill_o   = fifo_rd_fill;
    assign dbg_fifo_valid_o  = fifo_output_valid;
    assign dbg_mute_o        = mute_active;
    assign dbg_slip_o        = USE_FIFO && clean_frame_done &&
                               (fifo_repeat || drop_pending);
    assign dbg_rx_frame_done_o = rx_frame_done;
    assign dbg_mck_buf_o = mck_buf;

`ifdef SYNTHESIS
    // BCK lookahead: value clean_bck will take two MCK edges from now
    // (one edge for the D register, one for the ODDR sample), so the
    // ODDR output transition coincides with the clean_bck transition.
    // clean_bck toggles every MCK_PER_BCK/2 MCK cycles.
    logic [2:0] bck_div_mirror = 3'd0;
    logic       bck_val_mirror = 1'b0;
    always_ff @(posedge mck_buf or posedge rst_mck) begin
        if (rst_mck) begin
            bck_div_mirror <= 3'd0;
            bck_val_mirror <= 1'b0;
        end else if (bck_div_mirror >= (MCK_PER_BCK/2 - 1)) begin
            bck_div_mirror <= 3'd0;
            bck_val_mirror <= ~bck_val_mirror;
        end else begin
            bck_div_mirror <= bck_div_mirror + 3'd1;
        end
    end
    // Toggles within the next two edges: div at max (toggle next edge)
    // or max-1 (toggle in two edges); MCK_PER_BCK=2 toggles every edge.
    wire bck_toggle_1 = (bck_div_mirror >= (MCK_PER_BCK/2 - 1));
    wire bck_toggle_2 = (MCK_PER_BCK == 2) ||
                        (bck_div_mirror == (MCK_PER_BCK/2 - 2));
    wire bck_next2 = bck_val_mirror ^ bck_toggle_1 ^ bck_toggle_2;
    wire bck_d = INV_BCK ? ~bck_next2 : bck_next2;

    logic oddr_bck_d, oddr_sdo2_d, oddr_le2_d, oddr_sdo3_d, oddr_le3_d;
    logic oddr_sdo2_d0, oddr_le2_d0, oddr_sdo3_d0, oddr_le3_d0;
    // At MCK_PER_BCK=2 the ODDR D1 slot places SDO/LE transitions a
    // quarter BCK after the internal update (D0 holds the old value);
    // at wider ratios D0=D1 transitions one MCK after update, still
    // centered. Either way setup to the next BCK posedge >= 1/4 BCK.
    always_ff @(posedge mck_buf or posedge rst_mck) begin
        if (rst_mck) begin
            oddr_sdo2_d0 <= 1'b0; oddr_le2_d0 <= 1'b0;
            oddr_sdo3_d0 <= 1'b0; oddr_le3_d0 <= 1'b0;
        end else begin
            oddr_sdo2_d0 <= oddr_sdo2_d; oddr_le2_d0 <= oddr_le2_d;
            oddr_sdo3_d0 <= oddr_sdo3_d; oddr_le3_d0 <= oddr_le3_d;
        end
    end
    wire sdo2_d0 = (MCK_PER_BCK == 2) ? oddr_sdo2_d0 : oddr_sdo2_d;
    wire le2_d0  = (MCK_PER_BCK == 2) ? oddr_le2_d0  : oddr_le2_d;
    wire sdo3_d0 = (MCK_PER_BCK == 2) ? oddr_sdo3_d0 : oddr_sdo3_d;
    wire le3_d0  = (MCK_PER_BCK == 2) ? oddr_le3_d0  : oddr_le3_d;
    always_ff @(posedge mck_buf or posedge rst_mck) begin
        if (rst_mck) begin
            oddr_bck_d  <= INV_BCK ? 1'b1 : 1'b0;
            oddr_sdo2_d <= 1'b0;
            oddr_le2_d  <= 1'b0;
            oddr_sdo3_d <= 1'b0;
            oddr_le3_d  <= 1'b0;
        end else begin
            oddr_bck_d  <= bck_d;
            oddr_sdo2_d <= sdo2_int;
            oddr_le2_d  <= le2_int;
            oddr_sdo3_d <= sdo3_int;
            oddr_le3_d  <= le3_int;
        end
    end

    generate
        if (ENABLE_FIFO) begin : gen_fifo_oddr
            ODDRX1F oddr_bck2 (.D0(oddr_bck_d), .D1(oddr_bck_d),
                               .SCLK(mck_buf), .RST(rst_mck), .Q(bck2_o));
            ODDRX1F oddr_bck3 (.D0(oddr_bck_d), .D1(oddr_bck_d),
                               .SCLK(mck_buf), .RST(rst_mck), .Q(bck3_o));
            ODDRX1F oddr_sdo2 (.D0(sdo2_d0), .D1(oddr_sdo2_d),
                               .SCLK(mck_buf), .RST(rst_mck), .Q(sdo2_o));
            ODDRX1F oddr_le2  (.D0(le2_d0), .D1(oddr_le2_d),
                               .SCLK(mck_buf), .RST(rst_mck), .Q(le2_o));
            ODDRX1F oddr_sdo3 (.D0(sdo3_d0), .D1(oddr_sdo3_d),
                               .SCLK(mck_buf), .RST(rst_mck), .Q(sdo3_o));
            ODDRX1F oddr_le3  (.D0(le3_d0), .D1(oddr_le3_d),
                               .SCLK(mck_buf), .RST(rst_mck), .Q(le3_o));
        end else begin : gen_nofifo_oddr
            // Source-clocked mode: BCK/SDO/LE follow the input clock.
            assign bck2_o = INV_BCK ? ~bck_i : bck_i;
            assign bck3_o = INV_BCK ? ~bck_i : bck_i;
            assign sdo2_o = sdo2_int;
            assign le2_o  = le2_int;
            assign sdo3_o = sdo3_int;
            assign le3_o  = le3_int;
        end
    endgenerate

`else
    // Behavioral model of the ODDR output stage for iverilog: BCK edges
    // coincident with clean_bck; SDO/LE delayed one MCK (ODDR sample).
    generate
        if (ENABLE_FIFO) begin : gen_fifo_oddr_model
            logic sdo2_q = 1'b0, le2_q = 1'b0, sdo3_q = 1'b0, le3_q = 1'b0;
            if (MCK_PER_BCK == 2) begin : gen_oddr_model_half
                // D1-slot transition: quarter BCK after internal update.
                always_ff @(negedge mck_buf or posedge rst_mck) begin
                    if (rst_mck) begin
                        sdo2_q <= 1'b0; le2_q <= 1'b0;
                        sdo3_q <= 1'b0; le3_q <= 1'b0;
                    end else begin
                        sdo2_q <= sdo2_int; le2_q <= le2_int;
                        sdo3_q <= sdo3_int; le3_q <= le3_int;
                    end
                end
            end else begin : gen_oddr_model_full
                always_ff @(posedge mck_buf or posedge rst_mck) begin
                    if (rst_mck) begin
                        sdo2_q <= 1'b0; le2_q <= 1'b0;
                        sdo3_q <= 1'b0; le3_q <= 1'b0;
                    end else begin
                        sdo2_q <= sdo2_int; le2_q <= le2_int;
                        sdo3_q <= sdo3_int; le3_q <= le3_int;
                    end
                end
            end
            assign bck2_o = stage_bck ^ (INV_BCK != 0);
            assign bck3_o = stage_bck ^ (INV_BCK != 0);
            assign sdo2_o = sdo2_q;
            assign le2_o  = le2_q;
            assign sdo3_o = sdo3_q;
            assign le3_o  = le3_q;
        end else begin : gen_nofifo_oddr_model
            assign bck2_o = stage_bck ^ (INV_BCK != 0);
            assign bck3_o = stage_bck ^ (INV_BCK != 0);
            assign sdo2_o = sdo2_int;
            assign le2_o  = le2_int;
            assign sdo3_o = sdo3_int;
            assign le3_o  = le3_int;
        end
    endgenerate
`endif

endmodule
