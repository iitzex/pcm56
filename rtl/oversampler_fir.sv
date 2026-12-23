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
//   INVERSE_SINC=1 enables a 15-tap input-rate pre-compensator (below)
//   ahead of the half-band stage; the half-band coefficients themselves
//   are unchanged, so the -89 dB stopband is preserved. (The former
//   in-stage coeff_p0_is set only recovered half the droop and degraded
//   the stopband to -27 dB: the half-band constraint H(w)+H(pi-w)=2 ties
//   passband boost to mirror-frequency stopband loss. It is removed.)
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
    parameter int INVERSE_SINC = 0, // 1: 15-tap input-rate ZOH pre-comp
    parameter int PRECOMP_OS4  = 0, // pre-comp coeff set: 0=OS2 latch, 1=OS4
    parameter int PRECOMP_HEADROOM = 1 // 1 (default): scale pre-comp
                                       // output by 30057/32768
                                       // (-0.75 dB) so the HF boost
                                       // can never clip; 0: unity
                                       // gain, HF peaks near FS
                                       // saturate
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
    localparam logic [1:0] PHASE_PRECOMP = 2'd3;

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

    // --------------------------------------------------------------------------
    // Inverse-sinc pre-compensator coefficients (INVERSE_SINC=1): 15-tap
    // symmetric FIR at the input rate, Q1.23, designed by
    // sim/analyze_fir_response.py precomp_ls() (weighted LS, target
    // x/sin(x) to 20 kHz, cosine taper to unity at Fs_in/2; verified by
    // sim/check_inverse_sinc.py and sim/check_coeff_drift.py).
    // Two sets because the ZOH droop depends on the DAC latch rate:
    // OS2 (latch 2*Fs_in) boost +0.75 dB at 20 kHz, OS4 +0.18 dB;
    // sharing one set would leave ~0.56 dB error. Coefficients are
    // normalized to Fs_in, so one set covers 44.1/48 kHz; do NOT enable
    // for 88.2/96 kHz input (OS2 set would over-boost ~+0.56 dB there) --
    // there is no Fs detection, this is a build-time choice (i2s_top).
    // Residual after compensation (44.1k in): OS2 -0.012 dB, OS4
    // -0.003 dB at 20 kHz; stopband unchanged (-89 dB, half-band intact).
    // Group delay +7 input samples. Sum|h| = 1.096 (OS2) / 1.023 (OS4):
    // near-full-scale HF peaks saturate in sat_trunc (clip, never wrap);
    // a 20 kHz sine clips above about -0.75 dBFS (OS2) / -0.18 dBFS
    // (OS4), 10 kHz above about -0.18/-0.05 dBFS. Default
    // PRECOMP_HEADROOM=1 scales z by -0.75 dB so those peaks never
    // clip, at a full-band -0.75 dB level cost; PRECOMP_HEADROOM=0
    // keeps unity DC gain for program material below the thresholds.
    // --------------------------------------------------------------------------
    function automatic logic signed [24:0] coeff_pre_os2;
        input logic [3:0] idx;
        case (idx)
            4'd0: coeff_pre_os2 = 25'sd0 - 25'sd461;
            4'd1: coeff_pre_os2 = 25'sd1554;
            4'd2: coeff_pre_os2 = 25'sd0 - 25'sd3651;
            4'd3: coeff_pre_os2 = 25'sd7845;
            4'd4: coeff_pre_os2 = 25'sd0 - 25'sd17261;
            4'd5: coeff_pre_os2 = 25'sd44208;
            4'd6: coeff_pre_os2 = 25'sd0 - 25'sd179852;
            4'd7: coeff_pre_os2 = 25'sd8683756;
            4'd8: coeff_pre_os2 = 25'sd0 - 25'sd179852;
            4'd9: coeff_pre_os2 = 25'sd44208;
            4'd10: coeff_pre_os2 = 25'sd0 - 25'sd17261;
            4'd11: coeff_pre_os2 = 25'sd7845;
            4'd12: coeff_pre_os2 = 25'sd0 - 25'sd3651;
            4'd13: coeff_pre_os2 = 25'sd1554;
            4'd14: coeff_pre_os2 = 25'sd0 - 25'sd461;
            /* verilator coverage_off */
            default: coeff_pre_os2 = 25'sd0;
            /* verilator coverage_on */
        endcase
    endfunction

    function automatic logic signed [24:0] coeff_pre_os4;
        input logic [3:0] idx;
        case (idx)
            4'd0: coeff_pre_os4 = 25'sd0 - 25'sd95;
            4'd1: coeff_pre_os4 = 25'sd339;
            4'd2: coeff_pre_os4 = 25'sd0 - 25'sd809;
            4'd3: coeff_pre_os4 = 25'sd1754;
            4'd4: coeff_pre_os4 = 25'sd0 - 25'sd3888;
            4'd5: coeff_pre_os4 = 25'sd10085;
            4'd6: coeff_pre_os4 = 25'sd0 - 25'sd43112;
            4'd7: coeff_pre_os4 = 25'sd8460049;
            4'd8: coeff_pre_os4 = 25'sd0 - 25'sd43112;
            4'd9: coeff_pre_os4 = 25'sd10085;
            4'd10: coeff_pre_os4 = 25'sd0 - 25'sd3888;
            4'd11: coeff_pre_os4 = 25'sd1754;
            4'd12: coeff_pre_os4 = 25'sd0 - 25'sd809;
            4'd13: coeff_pre_os4 = 25'sd339;
            4'd14: coeff_pre_os4 = 25'sd0 - 25'sd95;
            /* verilator coverage_off */
            default: coeff_pre_os4 = 25'sd0;
            /* verilator coverage_on */
        endcase
    endfunction

    function automatic logic signed [24:0] coeff_pre;
        input logic [3:0] idx;
        coeff_pre = PRECOMP_OS4 ? coeff_pre_os4(idx) : coeff_pre_os2(idx);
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
    // INVERSE_SINC=1: the newest history entry is the pre-compensated
    // sample, which is registered at the trigger edge (pre_new_* below),
    // so the write lands one cycle later (PHASE0 mac_step 1, address
    // wr_ptr after its increment; the concurrent BRAM read is history[2],
    // a different address). INVERSE_SINC=0 writes the raw input at the
    // trigger edge exactly as before.
    always_ff @(posedge clk_i) begin
        if (INVERSE_SINC) begin
            if (clk_en_i && !rst_i && phase == PHASE0 &&
                mac_step == 7'd1) begin
                hist_mem_l[wr_ptr] <= pre_new_l;
                hist_mem_r[wr_ptr] <= pre_new_r;
            end
        end else if (frame_trigger && !rst_i) begin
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

    // Pre-compensator state (INVERSE_SINC=1 only; optimized away when 0).
    // Scheduling: z[m] = sum_k c[k]*x[m-k] needs the newest input x[m]
    // only in the c[0] term, so the other 8 symmetric-pair terms are
    // precomputed as partial_* during the quiet window after the phase-0
    // burst (PHASE_PRECOMP, 8 MCK cycles reusing the MAC datapath), and
    // at the next frame trigger z[m] = sat_trunc(partial + c[0]*x[m]).
    // The coeff0*z[m] bypass term is folded into the PHASE0 mac_step-2
    // accumulation instead of the trigger cycle, so the phase-0 burst
    // length is unchanged (65 MCK) and 128Fs scheduling is unaffected:
    // burst 65 + phase-1 capture 2 + precomp partial 8 = 75 MCK of the
    // 128 MCK frame (256Fs: 75 of 256). Integer accumulation order does
    // not affect the result (no rounding until sat_trunc), so this is
    // bit-identical to a direct 15-tap convolution (model.py FirModel).
    // raw_hist_*[0] is the previous input sample x[m-1] during frame m,
    // [13] is x[m-14].
    logic [WIDTH-1:0]    raw_hist_l [0:13];
    logic [WIDTH-1:0]    raw_hist_r [0:13];
    logic signed [55:0]  partial_l = 56'd0, partial_r = 56'd0;
    logic [WIDTH-1:0]    pre_new_l = '0, pre_new_r = '0;

    wire [5:0] mac_step_lo = mac_step[5:0];
    // Generate-gated so INVERSE_SINC=0 synthesis is identical to the
    // pre-precompensator design (no operand muxes retained).
    wire signed [24:0] coeff_cur;
    generate
        if (INVERSE_SINC) begin : gen_coeff_mux
            assign coeff_cur = (phase == PHASE_PRECOMP) ?
                               coeff_pre(mac_step[3:0]) :
                               coeff_p0(mac_step_lo);
        end else begin : gen_coeff_flat
            assign coeff_cur = coeff_p0(mac_step_lo);
        end
    endgenerate
    // MAC data operand: BRAM history sample (phase 0), or the symmetric
    // pre-compensator pair sum (PHASE_PRECOMP step s uses coeff_pre[s]:
    // s=0: x[m-14]; s=1..6: x[m-s]+x[m-14+s]; s=7: x[m-7]; raw_hist
    // indices are delays from x[m-1]).
    function automatic logic signed [WIDTH:0] sext;
        input logic [WIDTH-1:0] x;
        sext = $signed({x[WIDTH-1], x});
    endfunction
    wire [2:0] mac_step_pre = mac_step[2:0];
    wire signed [WIDTH:0] pair_l =
        (mac_step_pre == 3'd0) ? sext(raw_hist_l[13]) :
        (mac_step_pre == 3'd1) ? sext(raw_hist_l[0]) + sext(raw_hist_l[12]) :
        (mac_step_pre == 3'd2) ? sext(raw_hist_l[1]) + sext(raw_hist_l[11]) :
        (mac_step_pre == 3'd3) ? sext(raw_hist_l[2]) + sext(raw_hist_l[10]) :
        (mac_step_pre == 3'd4) ? sext(raw_hist_l[3]) + sext(raw_hist_l[9]) :
        (mac_step_pre == 3'd5) ? sext(raw_hist_l[4]) + sext(raw_hist_l[8]) :
        (mac_step_pre == 3'd6) ? sext(raw_hist_l[5]) + sext(raw_hist_l[7]) :
                                 sext(raw_hist_l[6]);
    wire signed [WIDTH:0] pair_r =
        (mac_step_pre == 3'd0) ? sext(raw_hist_r[13]) :
        (mac_step_pre == 3'd1) ? sext(raw_hist_r[0]) + sext(raw_hist_r[12]) :
        (mac_step_pre == 3'd2) ? sext(raw_hist_r[1]) + sext(raw_hist_r[11]) :
        (mac_step_pre == 3'd3) ? sext(raw_hist_r[2]) + sext(raw_hist_r[10]) :
        (mac_step_pre == 3'd4) ? sext(raw_hist_r[3]) + sext(raw_hist_r[9]) :
        (mac_step_pre == 3'd5) ? sext(raw_hist_r[4]) + sext(raw_hist_r[8]) :
        (mac_step_pre == 3'd6) ? sext(raw_hist_r[5]) + sext(raw_hist_r[7]) :
                                 sext(raw_hist_r[6]);
    wire signed [WIDTH:0] mac_data_l, mac_data_r;
    generate
        if (INVERSE_SINC) begin : gen_data_mux
            assign mac_data_l = (phase == PHASE_PRECOMP) ? pair_l :
                                sext(rd_data_l);
            assign mac_data_r = (phase == PHASE_PRECOMP) ? pair_r :
                                sext(rd_data_r);
        end else begin : gen_data_flat
            assign mac_data_l = sext(rd_data_l);
            assign mac_data_r = sext(rd_data_r);
        end
    endgenerate
    wire signed [55:0] mac_prod_l = 56'($signed(mac_data_l) *
                                         $signed(coeff_cur));
    wire signed [55:0] mac_prod_r = 56'($signed(mac_data_r) *
                                         $signed(coeff_cur));
    // coeff_0 is a tiny constant (-89, Q1.23).
    // A generic $mul here infers MULT18X18D even with a constant operand
    // (the Verilator-only (* nomult *) attribute does not reach Yosys), so
    // the newest-sample bypass product is an explicit shift-add:
    //   89 = 64+16+8+1.  32-bit intermediates cannot
    // overflow (|89 * 2^23| < 2^30), and the 56-bit sign-extended
    // negation matches the RTL $mul semantics of the former expression.
    function automatic logic signed [55:0] mul_coeff0;
        input logic signed [WIDTH-1:0] x;
        logic signed [31:0] x32, p;
        begin
            x32 = $signed({{(32-WIDTH){x[WIDTH-1]}}, x});
            p = (x32 <<< 6) + (x32 <<< 4) + (x32 <<< 3) + x32;   // 89
            mul_coeff0 = -$signed({{(56-32){p[31]}}, p});
        end
    endfunction
    wire signed [55:0] bypass_prod_l = mul_coeff0(left_data_i);
    wire signed [55:0] bypass_prod_r = mul_coeff0(right_data_i);
    // coeff0 * newest pre-compensated sample, folded in at mac_step 2.
    wire signed [55:0] pre_bypass_l = mul_coeff0($signed(pre_new_l));
    wire signed [55:0] pre_bypass_r = mul_coeff0($signed(pre_new_r));

    // Pre-compensator c[0] is also a tiny constant (-461 OS2 / -95 OS4,
    // Q1.23): explicit shift-add, same MULT18X18D-avoidance as above.
    //   461 = 256+128+64+8+4+1, 95 = 64+16+8+4+2+1.
    function automatic logic signed [55:0] mul_pre0;
        input logic signed [WIDTH-1:0] x;
        // 40-bit intermediates: |461 * 2^23| < 2^32, but the x<<<8 term
        // alone overflows 32 bits for near-full-scale x.
        logic signed [39:0] x40, p;
        begin
            x40 = $signed({{(40-WIDTH){x[WIDTH-1]}}, x});
            if (PRECOMP_OS4)
                p = (x40 <<< 6) + (x40 <<< 4) + (x40 <<< 3) +
                    (x40 <<< 2) + (x40 <<< 1) + x40;              // 95
            else
                p = (x40 <<< 8) + (x40 <<< 7) + (x40 <<< 6) +
                    (x40 <<< 3) + (x40 <<< 2) + x40;              // 461
            mul_pre0 = -$signed({{(56-40){p[39]}}, p});
        end
    endfunction
    // Optional -0.75 dB headroom scaling of z[m] (PRECOMP_HEADROOM=1):
    // 30057/32768 = 0.91727 (-0.750 dB), shift-add, floor rounding
    // (arithmetic shift), applied after sat_trunc so |z|<=FS and the
    // scaled value can never clip. Costs full-band level (-0.75 dB)
    // in exchange for zero HF clipping at any input level.
    function automatic logic [WIDTH-1:0] scale_headroom;
        input logic [WIDTH-1:0] x;
        logic signed [39:0] x40, p;
        begin
            x40 = $signed({{(40-WIDTH){x[WIDTH-1]}}, x});
            // 30057 = 16384+8192+4096+1024+256+64+32+8+1
            p = (x40 <<< 14) + (x40 <<< 13) + (x40 <<< 12) +
                (x40 <<< 10) + (x40 <<< 8) + (x40 <<< 6) +
                (x40 <<< 5) + (x40 <<< 3) + x40;
            scale_headroom = (p >>> 15);
        end
    endfunction
    // Newest pre-compensated sample z[m] (combinational at trigger).
    wire [WIDTH-1:0] pre_raw_l = sat_trunc(partial_l +
                                           mul_pre0($signed(left_data_i)));
    wire [WIDTH-1:0] pre_raw_r = sat_trunc(partial_r +
                                           mul_pre0($signed(right_data_i)));
    wire [WIDTH-1:0] pre_next_l = PRECOMP_HEADROOM ?
                                  scale_headroom(pre_raw_l) : pre_raw_l;
    wire [WIDTH-1:0] pre_next_r = PRECOMP_HEADROOM ?
                                  scale_headroom(pre_raw_r) : pre_raw_r;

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
            partial_l    <= 56'd0;
            partial_r    <= 56'd0;
            pre_new_l    <= '0;
            pre_new_r    <= '0;
            for (int i = 0; i < 14; i++) begin
                raw_hist_l[i] <= '0;
                raw_hist_r[i] <= '0;
            end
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
                wr_ptr   <= wr_ptr + 6'd1;
                phase    <= PHASE0;
                mac_step <= 7'd1;
                if (INVERSE_SINC) begin
                    // Register z[m]; coeff0*z[m] folds in at mac_step 2
                    // and the history write lands at mac_step 1, so the
                    // burst length is unchanged. Shift raw history.
                    accum_l   <= 56'd0;
                    accum_r   <= 56'd0;
                    pre_new_l <= pre_next_l;
                    pre_new_r <= pre_next_r;
                    for (int i = 13; i > 0; i--) begin
                        raw_hist_l[i] <= raw_hist_l[i-1];
                        raw_hist_r[i] <= raw_hist_r[i-1];
                    end
                    raw_hist_l[0] <= left_data_i;
                    raw_hist_r[0] <= right_data_i;
                end else begin
                    // Newest sample bypass: accum = coeff0 * input,
                    // history write lands at wr_ptr+1 (write port above).
                    accum_l  <= bypass_prod_l;
                    accum_r  <= bypass_prod_r;
                end
            end else if (phase == PHASE0) begin
                if (mac_step < PHASE0_TAPS) begin
                    accum_l <= accum_l + mac_prod_l +
                        ((INVERSE_SINC && mac_step == 7'd2) ?
                         pre_bypass_l : 56'd0);
                    accum_r <= accum_r + mac_prod_r +
                        ((INVERSE_SINC && mac_step == 7'd2) ?
                         pre_bypass_r : 56'd0);
                    mac_step <= mac_step + 7'd1;
                end else begin
                    // Phase 0 done: load output directly (sampled by DSP
                    // at bit_cnt 33; quiet from here to the next frame
                    // except the 2-cycle phase-1 capture and, with
                    // INVERSE_SINC, the 8-cycle precomp partial below).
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
                    phase    <= INVERSE_SINC ? PHASE_PRECOMP : PHASE_IDLE;
                    mac_step <= 7'd0;
                end else begin
                    mac_step <= mac_step + 7'd1;
                end
            end else if (phase == PHASE_PRECOMP) begin
                // 8 symmetric-pair terms of next frame's z[m+1] partial
                // (all but c[0]*x[m+1]); reuses the MAC datapath in the
                // quiet window. Step 0 loads, steps 1..7 accumulate.
                if (mac_step == 7'd0) begin
                    partial_l <= mac_prod_l;
                    partial_r <= mac_prod_r;
                end else begin
                    partial_l <= partial_l + mac_prod_l;
                    partial_r <= partial_r + mac_prod_r;
                end
                if (mac_step == 7'd7) begin
                    phase    <= PHASE_IDLE;
                    mac_step <= 7'd0;
                end else begin
                    mac_step <= mac_step + 7'd1;
                end
            end
        end
    end

endmodule
