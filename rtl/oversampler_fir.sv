`timescale 1ns/1ps
// ==============================================================================
// 127-Tap Half-Band Polyphase FIR Oversampler (2x)
// SystemVerilog (IEEE 1800-2012) — Yosys-compatible subset.
//
// DSP Architecture & Theory:
// - Oversampling Factor: 2x interpolation via zero-insertion followed by FIR filtering.
// - Filter taps: 127-tap linear-phase half-band FIR (weighted least squares,
//   passband 0..20 kHz, stopband from 24.1 kHz at 44.1 kHz in; see
//   sim/design_fir_coeffs.py and sim/analyze_fir_response.py).
// - Polyphase decomposition splits the 127-tap filter into two phases:
//   - Phase 0 (Even taps): 64 coefficients (indices 0, 2, ..., 126).
//   - Phase 1 (Odd taps): 63 coefficients (indices 1, 3, ..., 125); half-band
//     property makes all of these zero except the center tap (= 1.0), so the
//     phase-1 output is the input delayed by 31 samples.
// - Coeff scaling: Fixed-point signed coefficients scaled by 2^23 (Q1.23 format).
// - No inverse-sinc compensation by default: the digital passband is flat, so
//   the DAC zero-order-hold droop remains (about -0.74 dB at 20 kHz, 44.1k in).
//   INVERSE_SINC=1 selects a droop-compensating coefficient set instead.
// - Measured response (Q1.23): passband -0.0003..+0.0002 dB to 20 kHz,
//   -6.02 dB at Fs_in/2, stopband max -89.3 dB from 24.1 kHz (44.1 kHz in).
//
// Scheduling: clk_i is MCK (128/256/512Fs). Phase 0 needs 64 MAC steps, which
// no longer fits the 32 BCK steps of a half frame, so the MAC bursts at MCK
// rate starting at frame arrival and finishes ~65 MCK cycles later (bit_cnt
// ~32 at 128Fs, ~16 at 256Fs), then stays quiet until the next frame. The
// phase-0 result is loaded straight into the output register on completion;
// downstream only samples it at dsp_update (bit_cnt 33), and phase 1 is
// loaded at bit_cnt 0 as before, so the output sample sequence is unchanged.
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

    localparam logic [6:0] PHASE0_TAPS = 7'd64;
    localparam logic [1:0] PHASE_IDLE = 2'd0;
    localparam logic [1:0] PHASE0 = 2'd1;
    localparam logic [1:0] PHASE1 = 2'd2;

    // --------------------------------------------------------------------------
    // Coefficient ROM (Case-based, subtraction used for negative values for Yosys)
    // --------------------------------------------------------------------------
    // Phase 0: Even tap coefficients (scaled by 2^23)
    function automatic logic signed [24:0] coeff_p0;
        input logic [5:0] idx;
        case (idx)
            6'd0: coeff_p0 = 25'sd0 - 25'sd89;
            6'd1: coeff_p0 = 25'sd221;
            6'd2: coeff_p0 = 25'sd0 - 25'sd446;
            6'd3: coeff_p0 = 25'sd801;
            6'd4: coeff_p0 = 25'sd0 - 25'sd1334;
            6'd5: coeff_p0 = 25'sd2105;
            6'd6: coeff_p0 = 25'sd0 - 25'sd3181;
            6'd7: coeff_p0 = 25'sd4647;
            6'd8: coeff_p0 = 25'sd0 - 25'sd6596;
            6'd9: coeff_p0 = 25'sd9140;
            6'd10: coeff_p0 = 25'sd0 - 25'sd12402;
            6'd11: coeff_p0 = 25'sd16524;
            6'd12: coeff_p0 = 25'sd0 - 25'sd21664;
            6'd13: coeff_p0 = 25'sd28003;
            6'd14: coeff_p0 = 25'sd0 - 25'sd35741;
            6'd15: coeff_p0 = 25'sd45108;
            6'd16: coeff_p0 = 25'sd0 - 25'sd56370;
            6'd17: coeff_p0 = 25'sd69840;
            6'd18: coeff_p0 = 25'sd0 - 25'sd85894;
            6'd19: coeff_p0 = 25'sd104999;
            6'd20: coeff_p0 = 25'sd0 - 25'sd127759;
            6'd21: coeff_p0 = 25'sd154976;
            6'd22: coeff_p0 = 25'sd0 - 25'sd187769;
            6'd23: coeff_p0 = 25'sd227767;
            6'd24: coeff_p0 = 25'sd0 - 25'sd277454;
            6'd25: coeff_p0 = 25'sd340850;
            6'd26: coeff_p0 = 25'sd0 - 25'sd424917;
            6'd27: coeff_p0 = 25'sd542847;
            6'd28: coeff_p0 = 25'sd0 - 25'sd722994;
            6'd29: coeff_p0 = 25'sd1039226;
            6'd30: coeff_p0 = 25'sd0 - 25'sd1762675;
            6'd31: coeff_p0 = 25'sd5334517;
            6'd32: coeff_p0 = 25'sd5334517;
            6'd33: coeff_p0 = 25'sd0 - 25'sd1762675;
            6'd34: coeff_p0 = 25'sd1039226;
            6'd35: coeff_p0 = 25'sd0 - 25'sd722994;
            6'd36: coeff_p0 = 25'sd542847;
            6'd37: coeff_p0 = 25'sd0 - 25'sd424917;
            6'd38: coeff_p0 = 25'sd340850;
            6'd39: coeff_p0 = 25'sd0 - 25'sd277454;
            6'd40: coeff_p0 = 25'sd227767;
            6'd41: coeff_p0 = 25'sd0 - 25'sd187769;
            6'd42: coeff_p0 = 25'sd154976;
            6'd43: coeff_p0 = 25'sd0 - 25'sd127759;
            6'd44: coeff_p0 = 25'sd104999;
            6'd45: coeff_p0 = 25'sd0 - 25'sd85894;
            6'd46: coeff_p0 = 25'sd69840;
            6'd47: coeff_p0 = 25'sd0 - 25'sd56370;
            6'd48: coeff_p0 = 25'sd45108;
            6'd49: coeff_p0 = 25'sd0 - 25'sd35741;
            6'd50: coeff_p0 = 25'sd28003;
            6'd51: coeff_p0 = 25'sd0 - 25'sd21664;
            6'd52: coeff_p0 = 25'sd16524;
            6'd53: coeff_p0 = 25'sd0 - 25'sd12402;
            6'd54: coeff_p0 = 25'sd9140;
            6'd55: coeff_p0 = 25'sd0 - 25'sd6596;
            6'd56: coeff_p0 = 25'sd4647;
            6'd57: coeff_p0 = 25'sd0 - 25'sd3181;
            6'd58: coeff_p0 = 25'sd2105;
            6'd59: coeff_p0 = 25'sd0 - 25'sd1334;
            6'd60: coeff_p0 = 25'sd801;
            6'd61: coeff_p0 = 25'sd0 - 25'sd446;
            6'd62: coeff_p0 = 25'sd221;
            6'd63: coeff_p0 = 25'sd0 - 25'sd89;
            /* verilator coverage_off */
            default: coeff_p0 = 25'sd0;
            /* verilator coverage_on */
        endcase
    endfunction

    // Phase 1: Odd tap coefficients (scaled by 2^23). All zero except the
    // center tap; kept as a table so sim/gen_fir_vectors.py can parse and
    // verify the half-band property (RTL uses the pure-delay path below).
    // Not executed in RTL (pure-delay phase 1), and mac_step never exceeds
    // PHASE0_TAPS so the p0 defaults are unreachable: excluded from the
    // coverage denominator on purpose (see sim/coverage/run_cov.py).
    /* verilator coverage_off */
    function automatic logic signed [24:0] coeff_p1;
        input logic [5:0] idx;
        case (idx)
            6'd0: coeff_p1 = 25'sd0;
            6'd1: coeff_p1 = 25'sd0;
            6'd2: coeff_p1 = 25'sd0;
            6'd3: coeff_p1 = 25'sd0;
            6'd4: coeff_p1 = 25'sd0;
            6'd5: coeff_p1 = 25'sd0;
            6'd6: coeff_p1 = 25'sd0;
            6'd7: coeff_p1 = 25'sd0;
            6'd8: coeff_p1 = 25'sd0;
            6'd9: coeff_p1 = 25'sd0;
            6'd10: coeff_p1 = 25'sd0;
            6'd11: coeff_p1 = 25'sd0;
            6'd12: coeff_p1 = 25'sd0;
            6'd13: coeff_p1 = 25'sd0;
            6'd14: coeff_p1 = 25'sd0;
            6'd15: coeff_p1 = 25'sd0;
            6'd16: coeff_p1 = 25'sd0;
            6'd17: coeff_p1 = 25'sd0;
            6'd18: coeff_p1 = 25'sd0;
            6'd19: coeff_p1 = 25'sd0;
            6'd20: coeff_p1 = 25'sd0;
            6'd21: coeff_p1 = 25'sd0;
            6'd22: coeff_p1 = 25'sd0;
            6'd23: coeff_p1 = 25'sd0;
            6'd24: coeff_p1 = 25'sd0;
            6'd25: coeff_p1 = 25'sd0;
            6'd26: coeff_p1 = 25'sd0;
            6'd27: coeff_p1 = 25'sd0;
            6'd28: coeff_p1 = 25'sd0;
            6'd29: coeff_p1 = 25'sd0;
            6'd30: coeff_p1 = 25'sd0;
            6'd31: coeff_p1 = 25'sd8388608;
            6'd32: coeff_p1 = 25'sd0;
            6'd33: coeff_p1 = 25'sd0;
            6'd34: coeff_p1 = 25'sd0;
            6'd35: coeff_p1 = 25'sd0;
            6'd36: coeff_p1 = 25'sd0;
            6'd37: coeff_p1 = 25'sd0;
            6'd38: coeff_p1 = 25'sd0;
            6'd39: coeff_p1 = 25'sd0;
            6'd40: coeff_p1 = 25'sd0;
            6'd41: coeff_p1 = 25'sd0;
            6'd42: coeff_p1 = 25'sd0;
            6'd43: coeff_p1 = 25'sd0;
            6'd44: coeff_p1 = 25'sd0;
            6'd45: coeff_p1 = 25'sd0;
            6'd46: coeff_p1 = 25'sd0;
            6'd47: coeff_p1 = 25'sd0;
            6'd48: coeff_p1 = 25'sd0;
            6'd49: coeff_p1 = 25'sd0;
            6'd50: coeff_p1 = 25'sd0;
            6'd51: coeff_p1 = 25'sd0;
            6'd52: coeff_p1 = 25'sd0;
            6'd53: coeff_p1 = 25'sd0;
            6'd54: coeff_p1 = 25'sd0;
            6'd55: coeff_p1 = 25'sd0;
            6'd56: coeff_p1 = 25'sd0;
            6'd57: coeff_p1 = 25'sd0;
            6'd58: coeff_p1 = 25'sd0;
            6'd59: coeff_p1 = 25'sd0;
            6'd60: coeff_p1 = 25'sd0;
            6'd61: coeff_p1 = 25'sd0;
            6'd62: coeff_p1 = 25'sd0;
            default: coeff_p1 = 25'sd0;
        endcase
    endfunction
    /* verilator coverage_on */

    // Phase 0 inverse-sinc variant (INVERSE_SINC=1): passband boosted
    // toward x/sin(x) ZOH compensation at the cost of stopband.
    // Phase 1 unchanged.
    function automatic logic signed [24:0] coeff_p0_is;
        input logic [5:0] idx;
        case (idx)
            6'd0: coeff_p0_is = 25'sd0 - 25'sd99;
            6'd1: coeff_p0_is = 25'sd246;
            6'd2: coeff_p0_is = 25'sd0 - 25'sd495;
            6'd3: coeff_p0_is = 25'sd889;
            6'd4: coeff_p0_is = 25'sd0 - 25'sd1482;
            6'd5: coeff_p0_is = 25'sd2337;
            6'd6: coeff_p0_is = 25'sd0 - 25'sd3533;
            6'd7: coeff_p0_is = 25'sd5160;
            6'd8: coeff_p0_is = 25'sd0 - 25'sd7325;
            6'd9: coeff_p0_is = 25'sd10150;
            6'd10: coeff_p0_is = 25'sd0 - 25'sd13772;
            6'd11: coeff_p0_is = 25'sd18350;
            6'd12: coeff_p0_is = 25'sd0 - 25'sd24058;
            6'd13: coeff_p0_is = 25'sd31097;
            6'd14: coeff_p0_is = 25'sd0 - 25'sd39689;
            6'd15: coeff_p0_is = 25'sd50091;
            6'd16: coeff_p0_is = 25'sd0 - 25'sd62597;
            6'd17: coeff_p0_is = 25'sd77553;
            6'd18: coeff_p0_is = 25'sd0 - 25'sd95377;
            6'd19: coeff_p0_is = 25'sd116590;
            6'd20: coeff_p0_is = 25'sd0 - 25'sd141856;
            6'd21: coeff_p0_is = 25'sd172069;
            6'd22: coeff_p0_is = 25'sd0 - 25'sd208468;
            6'd23: coeff_p0_is = 25'sd252855;
            6'd24: coeff_p0_is = 25'sd0 - 25'sd307981;
            6'd25: coeff_p0_is = 25'sd378290;
            6'd26: coeff_p0_is = 25'sd0 - 25'sd471465;
            6'd27: coeff_p0_is = 25'sd602038;
            6'd28: coeff_p0_is = 25'sd0 - 25'sd801108;
            6'd29: coeff_p0_is = 25'sd1149022;
            6'd30: coeff_p0_is = 25'sd0 - 25'sd1934248;
            6'd31: coeff_p0_is = 25'sd5441100;
            6'd32: coeff_p0_is = 25'sd5441100;
            6'd33: coeff_p0_is = 25'sd0 - 25'sd1934248;
            6'd34: coeff_p0_is = 25'sd1149022;
            6'd35: coeff_p0_is = 25'sd0 - 25'sd801108;
            6'd36: coeff_p0_is = 25'sd602038;
            6'd37: coeff_p0_is = 25'sd0 - 25'sd471465;
            6'd38: coeff_p0_is = 25'sd378290;
            6'd39: coeff_p0_is = 25'sd0 - 25'sd307981;
            6'd40: coeff_p0_is = 25'sd252855;
            6'd41: coeff_p0_is = 25'sd0 - 25'sd208468;
            6'd42: coeff_p0_is = 25'sd172069;
            6'd43: coeff_p0_is = 25'sd0 - 25'sd141856;
            6'd44: coeff_p0_is = 25'sd116590;
            6'd45: coeff_p0_is = 25'sd0 - 25'sd95377;
            6'd46: coeff_p0_is = 25'sd77553;
            6'd47: coeff_p0_is = 25'sd0 - 25'sd62597;
            6'd48: coeff_p0_is = 25'sd50091;
            6'd49: coeff_p0_is = 25'sd0 - 25'sd39689;
            6'd50: coeff_p0_is = 25'sd31097;
            6'd51: coeff_p0_is = 25'sd0 - 25'sd24058;
            6'd52: coeff_p0_is = 25'sd18350;
            6'd53: coeff_p0_is = 25'sd0 - 25'sd13772;
            6'd54: coeff_p0_is = 25'sd10150;
            6'd55: coeff_p0_is = 25'sd0 - 25'sd7325;
            6'd56: coeff_p0_is = 25'sd5160;
            6'd57: coeff_p0_is = 25'sd0 - 25'sd3533;
            6'd58: coeff_p0_is = 25'sd2337;
            6'd59: coeff_p0_is = 25'sd0 - 25'sd1482;
            6'd60: coeff_p0_is = 25'sd889;
            6'd61: coeff_p0_is = 25'sd0 - 25'sd495;
            6'd62: coeff_p0_is = 25'sd246;
            6'd63: coeff_p0_is = 25'sd0 - 25'sd99;
            /* verilator coverage_off */
            default: coeff_p0_is = 25'sd0;
            /* verilator coverage_on */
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
    // History Buffer: circular BRAM (64 deep), newest sample at wr_ptr.
    // A shifting register history + 64:1 read mux would cost thousands of
    // LUT4; a circular buffer with synchronous BRAM read infers DP16KD.
    // MAC is pipelined one cycle for the BRAM read latency; the newest
    // sample bypasses the BRAM (coeff0 * input at the trigger edge), so
    // phase 0 completes 65 MCK cycles after frame arrival.
    // --------------------------------------------------------------------------
    logic [WIDTH-1:0] hist_mem_l [0:63];
    logic [WIDTH-1:0] hist_mem_r [0:63];
    initial begin
        for (int i = 0; i < 64; i++) begin
            hist_mem_l[i] = '0;
            hist_mem_r[i] = '0;
        end
    end

    logic [5:0] wr_ptr = 6'd0;          // index of newest sample
    logic [5:0] rd_addr;
    logic [WIDTH-1:0] rd_data_l, rd_data_r;
    always_ff @(posedge clk_i) begin
        rd_data_l <= hist_mem_l[rd_addr];
        rd_data_r <= hist_mem_r[rd_addr];
    end

    logic frame_done_d = 1'b0;
    wire  frame_trigger = clk_en_i && frame_done_i && !frame_done_d;

    // Write port in its own reset-free block so the memory infers DP16KD.
    always_ff @(posedge clk_i) begin
        if (frame_trigger && !rst_i) begin
            hist_mem_l[wr_ptr + 6'd1] <= left_data_i;
            hist_mem_r[wr_ptr + 6'd1] <= right_data_i;
        end
    end

    // --------------------------------------------------------------------------
    // MAC Sequential Execution State Machine (MCK-rate burst)
    // --------------------------------------------------------------------------
    logic [6:0]          mac_step = 7'd0;
    logic [1:0]          phase = PHASE_IDLE;
    logic [5:0]          bit_cnt_d = 6'd0;

    logic signed [55:0]  accum_l = 56'd0, accum_r = 56'd0;
    logic [WIDTH-1:0]    phase1_l = '0, phase1_r = '0;

    wire [5:0] mac_step_lo = mac_step[5:0];
    wire signed [24:0] coeff_cur = INVERSE_SINC ? coeff_p0_is(mac_step_lo)
                                                : coeff_p0(mac_step_lo);
    // coeff_0 is a tiny constant (-89 plain / -99 inverse-sinc, Q1.23).
    // A generic $mul here infers MULT18X18D even with a constant operand
    // (the Verilator-only (* nomult *) attribute does not reach Yosys), so
    // the newest-sample bypass product is an explicit shift-add:
    //   89 = 64+16+8+1, 99 = 64+32+2+1.  32-bit intermediates cannot
    // overflow (|89 * 2^23| < 2^30), and the 56-bit sign-extended
    // negation matches the RTL $mul semantics of the former expression.
    function automatic logic signed [55:0] mul_coeff0;
        input logic signed [WIDTH-1:0] x;
        logic signed [31:0] x32, p;
        begin
            x32 = $signed({{(32-WIDTH){x[WIDTH-1]}}, x});
            if (INVERSE_SINC)
                p = (x32 <<< 6) + (x32 <<< 5) + (x32 <<< 1) + x32;   // 99
            else
                p = (x32 <<< 6) + (x32 <<< 4) + (x32 <<< 3) + x32;   // 89
            mul_coeff0 = -$signed({{(56-32){p[31]}}, p});
        end
    endfunction
    wire signed [55:0] bypass_prod_l = mul_coeff0(left_data_i);
    wire signed [55:0] bypass_prod_r = mul_coeff0(right_data_i);

    // Read address: at the trigger cycle read history[1] (current wr_ptr,
    // before the new sample lands at wr_ptr+1); during phase 0 issue the
    // read for history[mac_step+1] while coeff[mac_step] accumulates;
    // phase 1 reads history[31] (half-band center tap).
    always_comb begin
        if (frame_trigger)
            rd_addr = wr_ptr;
        else if (phase == PHASE0)
            rd_addr = wr_ptr - mac_step_lo - 6'd1;
        else if (phase == PHASE1 && mac_step == 7'd0)
            rd_addr = wr_ptr - 6'd31;
        else
            rd_addr = wr_ptr;
    end

    always_ff @(posedge clk_i or posedge rst_i) begin
        if (rst_i) begin
            mac_step     <= 7'd0;
            phase        <= PHASE_IDLE;
            wr_ptr       <= 6'd0;
            left_data_o  <= '0;
            right_data_o <= '0;
            accum_l      <= 56'd0;
            accum_r      <= 56'd0;
            phase1_l     <= '0;
            phase1_r     <= '0;
            frame_done_d <= 1'b0;
            bit_cnt_d    <= 6'd0;
        end else if (clk_en_i) begin
            frame_done_d <= frame_done_i;
            bit_cnt_d    <= bit_cnt_i;

            // Phase 1 output latch at frame boundary (bit_cnt wraps to 0).
            if (bit_cnt_i == 6'd0 && bit_cnt_d != 6'd0) begin
                left_data_o  <= phase1_l;
                right_data_o <= phase1_r;
            end

            if (frame_trigger) begin
                // Newest sample bypass: accum = coeff0 * input, history
                // write lands at wr_ptr+1 (write port above).
                wr_ptr   <= wr_ptr + 6'd1;
                phase    <= PHASE0;
                mac_step <= 7'd1;
                accum_l  <= bypass_prod_l;
                accum_r  <= bypass_prod_r;
            end else if (phase == PHASE0) begin
                if (mac_step < PHASE0_TAPS) begin
                    accum_l <= accum_l + 56'($signed(rd_data_l) *
                                             $signed(coeff_cur));
                    accum_r <= accum_r + 56'($signed(rd_data_r) *
                                             $signed(coeff_cur));
                    mac_step <= mac_step + 7'd1;
                end else begin
                    // Phase 0 done: load output directly (sampled by DSP
                    // at bit_cnt 33; quiet from here to the next frame
                    // except the 2-cycle phase-1 capture below).
                    left_data_o  <= sat_trunc(accum_l);
                    right_data_o <= sat_trunc(accum_r);
                    phase    <= PHASE1;
                    mac_step <= 7'd0;
                end
            end else if (phase == PHASE1) begin
                // Half-band phase 1 is a pure delay: all coeff_p1 are zero
                // except center coeff_p1[31] = 1.0 (sim/check_coeff_drift.py
                // verifies), so phase1 = history[31] via the BRAM read.
                if (mac_step == 7'd1) begin
                    phase1_l <= rd_data_l;
                    phase1_r <= rd_data_r;
                    phase    <= PHASE_IDLE;
                    mac_step <= 7'd0;
                end else begin
                    mac_step <= mac_step + 7'd1;
                end
            end
        end
    end

endmodule
