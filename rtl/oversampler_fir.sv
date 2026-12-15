`timescale 1ns/1ps
// ==============================================================================
// 47-Tap Half-Band Polyphase FIR Oversampler (2x)
// SystemVerilog (IEEE 1800-2012) — Yosys-compatible subset.
//
// DSP Architecture & Theory:
// - Oversampling Factor: 2x interpolation via zero-insertion followed by FIR filtering.
// - Filter taps: 47-tap linear-phase half-band FIR (weighted least squares,
//   passband 0..0.45*Fs_in, stopband from 0.55*Fs_in; see
//   sim/design_fir_coeffs.py and sim/analyze_fir_response.py).
// - Polyphase decomposition splits the 47-tap filter into two phases:
//   - Phase 0 (Even taps): 24 coefficients (indices 0, 2, ..., 46).
//   - Phase 1 (Odd taps): 23 coefficients (indices 1, 3, ..., 45); half-band
//     property makes all of these zero except the center tap (= 1.0), so the
//     phase-1 output is the input delayed by 11 samples.
// - Coeff scaling: Fixed-point signed coefficients scaled by 2^23 (Q1.23 format).
// - No inverse-sinc compensation: the digital passband is flat, so the DAC
//   zero-order-hold droop remains (about -0.74 dB at 20 kHz for 44.1 kHz in).
// - Measured response: passband -0.13..+0.05 dB to 0.45*Fs_in, -6 dB at
//   Fs_in/2, stopband max -36.8 dB from 0.55*Fs_in.
// ==============================================================================
module oversampler_fir #(
    parameter int WIDTH = 24,
    parameter int INVERSE_SINC = 0  // 1: ZOH droop compensation coeff set
) (
    input  logic             clk_i,
    input  logic             rst_i,
    input  logic             clk_en_i,
    input  logic             frame_done_i,
    input  logic [5:0]       bit_cnt_i,

    input  logic [WIDTH-1:0] left_data_i,
    input  logic [WIDTH-1:0] right_data_i,

    output logic [WIDTH-1:0] left_data_o = '0,
    output logic [WIDTH-1:0] right_data_o = '0
);

    localparam int HISTORY_DEPTH = 24;
    localparam logic [4:0] PHASE0_TAPS = 5'd24;
    localparam logic [4:0] PHASE1_TAPS = 5'd23;
    localparam logic [5:0] MID_FRAME_BIT = 6'd32;
    localparam logic [1:0] PHASE_IDLE = 2'd0;
    localparam logic [1:0] PHASE0 = 2'd1;
    localparam logic [1:0] PHASE1 = 2'd2;

    // --------------------------------------------------------------------------
    // Coefficient ROM (Case-based, subtraction used for negative values for Yosys)
    // --------------------------------------------------------------------------
    // Phase 0: Even tap coefficients (scaled by 2^23)
    function automatic logic signed [24:0] coeff_p0;
        input logic [4:0] idx;
        case (idx)
            5'd0: coeff_p0 = 25'sd0 - 25'sd27369;
            5'd1: coeff_p0 = 25'sd48911;
            5'd2: coeff_p0 = 25'sd0 - 25'sd78429;
            5'd3: coeff_p0 = 25'sd118067;
            5'd4: coeff_p0 = 25'sd0 - 25'sd170396;
            5'd5: coeff_p0 = 25'sd239710;
            5'd6: coeff_p0 = 25'sd0 - 25'sd332784;
            5'd7: coeff_p0 = 25'sd462800;
            5'd8: coeff_p0 = 25'sd0 - 25'sd657635;
            5'd9: coeff_p0 = 25'sd990874;
            5'd10: coeff_p0 = 25'sd0 - 25'sd1732934;
            5'd11: coeff_p0 = 25'sd5324512;
            5'd12: coeff_p0 = 25'sd5324512;
            5'd13: coeff_p0 = 25'sd0 - 25'sd1732934;
            5'd14: coeff_p0 = 25'sd990874;
            5'd15: coeff_p0 = 25'sd0 - 25'sd657635;
            5'd16: coeff_p0 = 25'sd462800;
            5'd17: coeff_p0 = 25'sd0 - 25'sd332784;
            5'd18: coeff_p0 = 25'sd239710;
            5'd19: coeff_p0 = 25'sd0 - 25'sd170396;
            5'd20: coeff_p0 = 25'sd118067;
            5'd21: coeff_p0 = 25'sd0 - 25'sd78429;
            5'd22: coeff_p0 = 25'sd48911;
            5'd23: coeff_p0 = 25'sd0 - 25'sd27369;
            default: coeff_p0 = 25'sd0;
        endcase
    endfunction

    // Phase 1: Odd tap coefficients (scaled by 2^23)
    function automatic logic signed [24:0] coeff_p1;
        input logic [4:0] idx;
        case (idx)
            5'd0: coeff_p1 = 25'sd0;
            5'd1: coeff_p1 = 25'sd0;
            5'd2: coeff_p1 = 25'sd0;
            5'd3: coeff_p1 = 25'sd0;
            5'd4: coeff_p1 = 25'sd0;
            5'd5: coeff_p1 = 25'sd0;
            5'd6: coeff_p1 = 25'sd0;
            5'd7: coeff_p1 = 25'sd0;
            5'd8: coeff_p1 = 25'sd0;
            5'd9: coeff_p1 = 25'sd0;
            5'd10: coeff_p1 = 25'sd0;
            5'd11: coeff_p1 = 25'sd8388608;
            5'd12: coeff_p1 = 25'sd0;
            5'd13: coeff_p1 = 25'sd0;
            5'd14: coeff_p1 = 25'sd0;
            5'd15: coeff_p1 = 25'sd0;
            5'd16: coeff_p1 = 25'sd0;
            5'd17: coeff_p1 = 25'sd0;
            5'd18: coeff_p1 = 25'sd0;
            5'd19: coeff_p1 = 25'sd0;
            5'd20: coeff_p1 = 25'sd0;
            5'd21: coeff_p1 = 25'sd0;
            5'd22: coeff_p1 = 25'sd0;
            default: coeff_p1 = 25'sd0;
        endcase
    endfunction

    // Phase 0 inverse-sinc variant (INVERSE_SINC=1): passband boosted
    // toward x/sin(x) ZOH compensation (+0.42 dB at 0.4535*Fs_in) at the
    // cost of stopband (-21.9 dB vs -36.8 dB). Phase 1 unchanged.
    function automatic logic signed [24:0] coeff_p0_is;
        input logic [4:0] idx;
        case (idx)
            5'd0: coeff_p0_is = 25'sd0 - 25'sd32894;
            5'd1: coeff_p0_is = 25'sd58539;
            5'd2: coeff_p0_is = 25'sd0 - 25'sd94064;
            5'd3: coeff_p0_is = 25'sd141371;
            5'd4: coeff_p0_is = 25'sd0 - 25'sd204184;
            5'd5: coeff_p0_is = 25'sd286957;
            5'd6: coeff_p0_is = 25'sd0 - 25'sd398389;
            5'd7: coeff_p0_is = 25'sd553408;
            5'd8: coeff_p0_is = 25'sd0 - 25'sd785401;
            5'd9: coeff_p0_is = 25'sd1178908;
            5'd10: coeff_p0_is = 25'sd0 - 25'sd2036077;
            5'd11: coeff_p0_is = 25'sd5514376;
            5'd12: coeff_p0_is = 25'sd5514376;
            5'd13: coeff_p0_is = 25'sd0 - 25'sd2036077;
            5'd14: coeff_p0_is = 25'sd1178908;
            5'd15: coeff_p0_is = 25'sd0 - 25'sd785401;
            5'd16: coeff_p0_is = 25'sd553408;
            5'd17: coeff_p0_is = 25'sd0 - 25'sd398389;
            5'd18: coeff_p0_is = 25'sd286957;
            5'd19: coeff_p0_is = 25'sd0 - 25'sd204184;
            5'd20: coeff_p0_is = 25'sd141371;
            5'd21: coeff_p0_is = 25'sd0 - 25'sd94064;
            5'd22: coeff_p0_is = 25'sd58539;
            5'd23: coeff_p0_is = 25'sd0 - 25'sd32894;
            default: coeff_p0_is = 25'sd0;
        endcase
    endfunction

    // --------------------------------------------------------------------------
    // Parametric Saturation and Truncation Helper
    // Arithmetic right-shift by 23, clip to signed boundaries of target WIDTH.
    // --------------------------------------------------------------------------
    localparam logic signed [32:0] MAX_LIMIT = (1 << (WIDTH - 1)) - 1;
    localparam logic signed [32:0] MIN_LIMIT = -(1 << (WIDTH - 1));

    function automatic logic [WIDTH-1:0] sat_trunc;
        input logic signed [55:0] val;
        logic signed [32:0] shifted;
        begin
            shifted = val[55:23];
            if (shifted > MAX_LIMIT)
                sat_trunc = MAX_LIMIT[WIDTH-1:0];
            else if (shifted < MIN_LIMIT)
                sat_trunc = MIN_LIMIT[WIDTH-1:0];
            else
                sat_trunc = val[WIDTH+22:23];
        end
    endfunction

    // --------------------------------------------------------------------------
    // History Buffer: circular BRAM (32 deep), newest sample at wr_ptr.
    // A shifting register history + 24:1 read mux cost ~2000 LUT4; a
    // circular buffer with synchronous BRAM read infers DP16KD instead.
    // Symmetry folding was also tried and rejected (7807 LUT4: second mux
    // plus wider pre-add multiplier). MAC is pipelined one cycle for the
    // BRAM read latency; the integer sum is unchanged.
    // --------------------------------------------------------------------------
    logic [WIDTH-1:0] hist_mem_l [0:31];
    logic [WIDTH-1:0] hist_mem_r [0:31];
    initial begin
        for (int i = 0; i < 32; i++) begin
            hist_mem_l[i] = '0;
            hist_mem_r[i] = '0;
        end
    end

    logic [4:0] wr_ptr = 5'd0;          // index of newest sample
    logic [4:0] rd_addr;
    logic [WIDTH-1:0] rd_data_l, rd_data_r;
    always_ff @(posedge clk_i) begin
        rd_data_l <= hist_mem_l[rd_addr];
        rd_data_r <= hist_mem_r[rd_addr];
    end
    // Write port in its own reset-free block so the memory infers DP16KD.
    always_ff @(posedge clk_i) begin
        if (clk_en_i && frame_done_i && !rst_i) begin
            hist_mem_l[wr_ptr + 5'd1] <= left_data_i;
            hist_mem_r[wr_ptr + 5'd1] <= right_data_i;
        end
    end

    // --------------------------------------------------------------------------
    // MAC Sequential Execution State Machine
    // --------------------------------------------------------------------------
    logic [4:0]          mac_step = 5'd0;
    logic [1:0]          phase = PHASE_IDLE;

    logic signed [55:0]  accum_l = 56'd0, accum_r = 56'd0;
    logic [WIDTH-1:0]    phase0_l = '0, phase0_r = '0;
    logic [WIDTH-1:0]    phase1_l = '0, phase1_r = '0;

    // Read address: phase0 walks history[0..23], phase1 reads history[11]
    // (half-band center tap). Combinational so rd_data lands next edge.
    always_comb begin
        if (phase == PHASE1)
            rd_addr = wr_ptr - 5'd11;
        else
            rd_addr = wr_ptr - mac_step;
    end

    always_ff @(posedge clk_i or posedge rst_i) begin
        if (rst_i) begin
            mac_step     <= 5'd0;
            phase        <= PHASE_IDLE;
            wr_ptr       <= 5'd0;
            left_data_o  <= '0;
            right_data_o <= '0;
            accum_l      <= 56'd0;
            accum_r      <= 56'd0;
            phase0_l     <= '0; phase0_r <= '0;
            phase1_l     <= '0; phase1_r <= '0;
        end else if (clk_en_i) begin

            // Output Latch (synchronized to serialization edges)
            if (bit_cnt_i == 6'd0) begin
                left_data_o  <= phase1_l;
                right_data_o <= phase1_r;
            end else if (bit_cnt_i == MID_FRAME_BIT) begin
                left_data_o  <= phase0_l;
                right_data_o <= phase0_r;
            end

            // Frame Arrival: write newest sample, trigger Phase 0 MAC.
            // wr_ptr advances first so history[0] is the new sample.
            if (frame_done_i) begin
                wr_ptr   <= wr_ptr + 5'd1;
                phase    <= PHASE0;
                mac_step <= 5'd0;
                accum_l  <= 56'd0;
                accum_r  <= 56'd0;
            end

            // Mid-Frame trigger: Phase 1 (half-band pure delay, see below)
            if (bit_cnt_i == MID_FRAME_BIT && phase == PHASE_IDLE) begin
                phase    <= PHASE1;
                mac_step <= 5'd0;
            end

            // Phase 0 MAC, pipelined: mac_step issues the BRAM read for
            // history[mac_step]; the product for step k accumulates on the
            // following edge when rd_data holds history[k].
            if (phase == PHASE0) begin
                if (mac_step >= 5'd1 && mac_step <= PHASE0_TAPS) begin
                    accum_l <= accum_l + 56'($signed(rd_data_l) *
                                             $signed(INVERSE_SINC ? coeff_p0_is(mac_step - 5'd1) : coeff_p0(mac_step - 5'd1)));
                    accum_r <= accum_r + 56'($signed(rd_data_r) *
                                             $signed(INVERSE_SINC ? coeff_p0_is(mac_step - 5'd1) : coeff_p0(mac_step - 5'd1)));
                end
                if (mac_step == PHASE0_TAPS + 5'd1) begin
                    // One edge after the last product landed in accum.
                    phase0_l <= sat_trunc(accum_l);
                    phase0_r <= sat_trunc(accum_r);
                    phase    <= PHASE_IDLE;
                    mac_step <= 5'd0;
                end else begin
                    mac_step <= mac_step + 5'd1;
                end
            end else if (phase == PHASE1) begin
                // Half-band phase 1 is a pure delay: all coeff_p1 are zero
                // except center coeff_p1[11] = 1.0 (sim/check_coeff_drift.py
                // verifies), so phase1 = history[11] via the BRAM read.
                if (mac_step == 5'd1) begin
                    phase1_l <= rd_data_l;
                    phase1_r <= rd_data_r;
                    phase    <= PHASE_IDLE;
                    mac_step <= 5'd0;
                end else begin
                    mac_step <= mac_step + 5'd1;
                end
            end

        end
    end

endmodule
