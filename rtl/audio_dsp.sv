`timescale 1ns/1ps
// ==============================================================================
// Audio DSP Processing Unit (DSP Stage 1 - Parametric Bit-width Precision)
// SystemVerilog (IEEE 1800-2012) — Yosys-compatible subset.
//
// DSP Architecture & Theory:
// - Bit-depth reduction: Redirection from high-precision internal resolution (IN_WIDTH)
//   to target output DAC bit-depth (OUT_WIDTH) requires dithering to prevent
//   harmonic distortion and limit-cycles.
// - TPDF (Triangular Probability Density Function) Dither is achieved by taking the
//   difference of two independent, uniform RPDF (Rectangular PDF) noise processes.
// - TPDF noise is mathematically centered at zero and spans [-1 LSB, +1 LSB].
// - Noise source: Two independent 32-bit free-running Galois LFSR generators
//   using the maximal-period primitive polynomial: X^32 + X^22 + X^2 + X^1 + 1 (0x80200003).
// - Galois LFSRs run at the full master clock frequency to ensure they are
//   completely decorrelated from the audio sampling rates.
// - Saturation logic protects the signal from arithmetic overflow/underflow clipping.
//
// Software-only compensation (all defaults neutral = bit-identical):
// - Sign-offset predistortion: the PCM56 bipolar-zero (major-carry) step
//   error E makes positive codes sit E/2 high and negative codes E/2 low
//   (relative). Subtracting sign(x)*off (off = E/2, Q8.8 LSB16) before
//   quantization cancels the step; the error-feedback loop averages the
//   sub-LSB residue. off is per-chip/per-channel and must be measured:
//   a wrong sign doubles the step error instead of cancelling it.
// - Per-half gain predistortion: x *= (1 + gain/2^20), separate gain for
//   positive/negative half (unit ~0.954 ppm).
// - Zero-crossing glitch pulse compensation: on a sign change, subtract
//   sign(x)*glitch (Q8.8 LSB16) for that one sample, cancelling the
//   major-carry glitch area in the analog lowpass sense
//   (glitch_LSB ~ glitch_area / sample_period).
// - Dither amplitude scale and noise-shaper coefficient (Q8, 256 = 1.0)
//   for tuning; see docs/software-only.md for measured trade-offs.
// ==============================================================================
module audio_dsp #(
    parameter int IN_WIDTH  = 24,
    parameter int OUT_WIDTH = 16
) (
    input  logic                 clk_i,
    input  logic                 rst_i,
    input  logic                 dsp_update_i,
    input  logic [IN_WIDTH-1:0]  left_data_i,
    input  logic [IN_WIDTH-1:0]  right_data_i,

    // Calibration/compensation inputs (rtl/calib_regs.sv); neutral defaults
    // (en=0, coefficients 0, scales 256) reproduce the original datapath.
    input  logic                 comp_en_i,
    input  logic                 glitch_en_i,
    input  logic signed [15:0]   off_l_i,
    input  logic signed [15:0]   off_r_i,
    input  logic signed [15:0]   gain_pos_l_i,
    input  logic signed [15:0]   gain_neg_l_i,
    input  logic signed [15:0]   gain_pos_r_i,
    input  logic signed [15:0]   gain_neg_r_i,
    input  logic signed [15:0]   glitch_l_i,
    input  logic signed [15:0]   glitch_r_i,
    input  logic [8:0]           dither_scale_i,
    input  logic [8:0]           ns_coeff_i,
    input  logic                 ns2_en_i,  // 1: 2nd-order soft NS + HPDF

    output logic [OUT_WIDTH-1:0] left_data_o = '0,
    output logic [OUT_WIDTH-1:0] right_data_o = '0
);

    // --------------------------------------------------------------------------
    // Galois Linear Feedback Shift Registers (LFSRs) - Dual Coprime Generators
    // Toggle coverage excludes the LFSR declarations: the Galois period is
    // 2^N-1, so high bits (and the bit-0 feedback) cannot complete both
    // transitions within feasible simulation time. The dither only consumes
    // the low 8 bits, which are exercised every dsp_update.
    // --------------------------------------------------------------------------
    /* verilator coverage_off */
    logic [31:0] lfsr_l1 = 32'hACE1ACE1;
    logic [30:0] lfsr_l2 = 'h5A5A5A5A;
    logic [28:0] lfsr_r1 = 'h12345678;
    logic [24:0] lfsr_r2 = 'h1ABCDEF;
    /* verilator coverage_on */

    always_ff @(posedge clk_i or posedge rst_i) begin
        if (rst_i) begin
            lfsr_l1 <= 32'hACE1ACE1;
            lfsr_l2 <= 'h5A5A5A5A;
            lfsr_r1 <= 'h12345678;
            lfsr_r2 <= 'h1ABCDEF;
        end else begin
            // Galois shift steps with maximal-period primitive polynomials
            lfsr_l1 <= {lfsr_l1[30:0], 1'b0} ^ (lfsr_l1[31] ? 32'h80200003 : 32'd0);
            lfsr_l2 <= {lfsr_l2[29:0], 1'b0} ^ (lfsr_l2[30] ? 31'h8000001 : 31'd0);
            lfsr_r1 <= {lfsr_r1[27:0], 1'b0} ^ (lfsr_r1[28] ? 29'h4000001 : 29'd0);
            lfsr_r2 <= {lfsr_r2[23:0], 1'b0} ^ (lfsr_r2[24] ? 25'h200001 : 25'd0);
        end
    end

    // --------------------------------------------------------------------------
    // TPDF Noise Generation & Bit-Depth Saturation Limits
    // --------------------------------------------------------------------------
    localparam int TRUNC_BITS = IN_WIDTH - OUT_WIDTH;
    localparam logic signed [IN_WIDTH:0] MAX_VAL = $signed({2'b00, {(IN_WIDTH-1){1'b1}}});
    localparam logic signed [IN_WIDTH:0] MIN_VAL = $signed({2'b11, {(IN_WIDTH-1){1'b0}}});

    // Two RPDF values extracted and subtracted to produce Q-format TPDF noise
    logic signed [TRUNC_BITS:0] dither_l;
    logic signed [TRUNC_BITS:0] dither_r;
    
    assign dither_l = $signed({1'b0, lfsr_l1[TRUNC_BITS-1 : 0]}) -
                      $signed({1'b0, lfsr_l2[TRUNC_BITS-1 : 0]});
    
    assign dither_r = $signed({1'b0, lfsr_r1[TRUNC_BITS-1 : 0]}) -
                      $signed({1'b0, lfsr_r2[TRUNC_BITS-1 : 0]});

    // Dither amplitude scale (Q8; 256 = unity, exact) and sign extension.
    // dither is in 24-bit units (1 LSB16 = 256), range +-255.
    logic signed [IN_WIDTH:0] dither_l_ext;
    logic signed [IN_WIDTH:0] dither_r_ext;

    // HPDF dither (ns2 mode): first difference of one RPDF, scaled by
    // 181/256 ~= 0.707 for equal variance to TPDF. High-pass dither +
    // soft 2nd-order NS measured +1.0..2.5 dB SINAD at all levels in
    // the calibrated model (sim/thd_sinad_opt.py), idle spur unchanged.
    logic signed [8:0] hpdf_l, hpdf_r;
    // prev_rpdf bit 8 is structurally 0 (rpdf = {1'b0, lfsr[7:0]}); the
    // 9-bit width is needed for the signed difference below.
    /* verilator coverage_off */
    logic signed [8:0] prev_rpdf_l = '0, prev_rpdf_r = '0;
    /* verilator coverage_on */
    // 181 = 128+32+16+4+1 (shift-add; MULT18 budget is tight in OS4).
    // Keep the dither source at native 9-bit width so the scale product is
    // 9x9 (1 MULT18X18D per channel) rather than 25x9 (2 per channel).
    function automatic logic signed [8:0] mul181(
        input logic signed [8:0] v);
        logic signed [16:0] s;
        s = (v <<< 7) + (v <<< 5) + (v <<< 4) + (v <<< 2) + v;
        mul181 = s[16:8];
    endfunction
    assign hpdf_l = mul181($signed({1'b0, lfsr_l1[TRUNC_BITS-1:0]})
                           - prev_rpdf_l);
    assign hpdf_r = mul181($signed({1'b0, lfsr_r1[TRUNC_BITS-1:0]})
                           - prev_rpdf_r);

    logic signed [17:0] dither_prod_l, dither_prod_r;
    assign dither_prod_l = (ns2_en_i ? hpdf_l : dither_l)
                           * $signed({1'b0, dither_scale_i});
    assign dither_prod_r = (ns2_en_i ? hpdf_r : dither_r)
                           * $signed({1'b0, dither_scale_i});
    assign dither_l_ext = {{15{dither_prod_l[17]}}, dither_prod_l[17:8]};
    assign dither_r_ext = {{15{dither_prod_r[17]}}, dither_prod_r[17:8]};

    // --------------------------------------------------------------------------
    // 1st-Order Error Feedback Noise Shaper
    // --------------------------------------------------------------------------
    // Delayed error registers for 1st-order noise shaping
    logic signed [IN_WIDTH:0] err_l = '0;
    logic signed [IN_WIDTH:0] err_r = '0;
    logic signed [IN_WIDTH:0] err2_l = '0;  // e[n-2], ns2 mode
    logic signed [IN_WIDTH:0] err2_r = '0;

    // Combinatorial signals for the noise shaper feedback loop
    logic signed [IN_WIDTH:0] x_l, x_r;
    logic signed [IN_WIDTH:0] w_l, w_r;
    logic signed [IN_WIDTH:0] y_full_l, y_full_r;
    logic signed [IN_WIDTH:0] sat_l, sat_r;
    logic [OUT_WIDTH-1:0]     quantized_l, quantized_r;
    // y_full_prec low TRUNC_BITS bits are structural zeros (reconstructed
    // quantization grid); toggle coverage excludes the declaration.
    /* verilator coverage_off */
    logic signed [IN_WIDTH:0] y_full_prec_l, y_full_prec_r;
    /* verilator coverage_on */
    logic signed [IN_WIDTH:0] next_err_l, next_err_r;

    // 1. Inputs sign-extended to 25 bits
    assign x_l = $signed({left_data_i[IN_WIDTH-1], left_data_i});
    assign x_r = $signed({right_data_i[IN_WIDTH-1], right_data_i});

    // 1b. Compensation predistortion (bypassed when comp_en_i=0).
    // Q8.8 LSB16 coefficients are numerically equal to 24-bit units
    // (1 LSB16 = 256 units, Q8.8 value 256 = 1.0 LSB16 = 256 units).
    logic signed [IN_WIDTH:0] xc_l, xc_r;
    logic prev_sign_l = 1'b0, prev_sign_r = 1'b0;
    logic prev_big_l = 1'b0, prev_big_r = 1'b0;  // |prev x| > 2 LSB16
    logic prev_valid = 1'b0;

    function automatic logic signed [IN_WIDTH:0] compensate(
        input logic signed [IN_WIDTH:0] x,
        input logic signed [15:0] off,
        input logic signed [15:0] gain_pos,
        input logic signed [15:0] gain_neg,
        input logic signed [15:0] glitch,
        input logic prev_sign,
        input logic crossing);
        logic signed [15:0] gain;
        logic signed [IN_WIDTH+16:0] gain_prod;
        logic [IN_WIDTH:0] abs_x;
        logic [8:0] off_factor;
        logic signed [24:0] off_eff;
        begin
            gain = x[IN_WIDTH] ? gain_neg : gain_pos;
            gain_prod = x * gain;
            // Magnitude gating: sign-offset fades in over |x| 0..16 LSB16.
            // Below that the code sign is dither-dominated and full comp
            // is a square wave larger than the signal (model: -90 dBFS
            // THD +17 dB ungated, neutral gated; docs/software-only.md).
            abs_x = x[IN_WIDTH] ? -x : x;
            off_factor = (abs_x >> 4) > 256 ? 9'd256 : (abs_x >> 4);
            off_eff = (off * $signed({1'b0, off_factor})) >>> 8;
            compensate = x + (gain_prod >>> 20)
                         - (x[IN_WIDTH] ? -off_eff : off_eff);
            if (crossing)
                compensate = compensate
                    - (x[IN_WIDTH] ? -$signed({{(IN_WIDTH-15){glitch[15]}}, glitch})
                                   :  $signed({{(IN_WIDTH-15){glitch[15]}}, glitch}));
        end
    endfunction

    // Glitch pulse gated by previous magnitude: at very low level the
    // input-sign crossing does not track code major-carry events.
    wire crossing_l = glitch_en_i && prev_valid && prev_big_l &&
                      (x_l[IN_WIDTH] != prev_sign_l);
    wire crossing_r = glitch_en_i && prev_valid && prev_big_r &&
                      (x_r[IN_WIDTH] != prev_sign_r);

    // comp_en gates offset/gain terms, glitch_en gates the crossing pulse;
    // either alone works, both off is an exact bypass.
    assign xc_l = (comp_en_i || glitch_en_i) ?
        compensate(x_l, comp_en_i ? off_l_i : 16'sd0,
                   comp_en_i ? gain_pos_l_i : 16'sd0,
                   comp_en_i ? gain_neg_l_i : 16'sd0,
                   glitch_l_i, prev_sign_l, crossing_l) : x_l;
    assign xc_r = (comp_en_i || glitch_en_i) ?
        compensate(x_r, comp_en_i ? off_r_i : 16'sd0,
                   comp_en_i ? gain_pos_r_i : 16'sd0,
                   comp_en_i ? gain_neg_r_i : 16'sd0,
                   glitch_r_i, prev_sign_r, crossing_r) : x_r;

    // 2. Error feedback. Legacy: 1st-order, ns_coeff 256 = unity.
    // ns2 mode: w = xc - (307*e[n-1] - 77*e[n-2])/256, i.e. coeffs
    // (1.199, -0.301) -- damped 2nd-order NTF, stable at full scale,
    // best SINAD/idle-tone trade in the model sweep. ns_coeff_i is
    // ignored in ns2 mode (coefficients are the tuned constants).
    // 307 = 256+32+16+2+1, 77 = 64+8+4+1 (shift-add, see mul181)
    function automatic logic signed [IN_WIDTH:0] ns2_fb(
        input logic signed [IN_WIDTH:0] e1,
        input logic signed [IN_WIDTH:0] e2);
        ns2_fb = (((e1 <<< 8) + (e1 <<< 5) + (e1 <<< 4) + (e1 <<< 1) + e1)
                  - ((e2 <<< 6) + (e2 <<< 3) + (e2 <<< 2) + e2)) >>> 8;
    endfunction
    assign w_l = ns2_en_i ? xc_l - ns2_fb(err_l, err2_l)
                          : xc_l - ((err_l * $signed({1'b0, ns_coeff_i})) >>> 8);
    assign w_r = ns2_en_i ? xc_r - ns2_fb(err_r, err2_r)
                          : xc_r - ((err_r * $signed({1'b0, ns_coeff_i})) >>> 8);

    // 3. Add TPDF dither
    assign y_full_l = w_l + dither_l_ext;
    assign y_full_r = w_r + dither_r_ext;

    // 4. Apply saturation clipping to prevent arithmetic overflow before truncation
    assign sat_l = (y_full_l > MAX_VAL) ? MAX_VAL :
                   (y_full_l < MIN_VAL) ? MIN_VAL : y_full_l;

    assign sat_r = (y_full_r > MAX_VAL) ? MAX_VAL :
                   (y_full_r < MIN_VAL) ? MIN_VAL : y_full_r;

    // 5. Truncate to OUT_WIDTH (16-bit output)
    assign quantized_l = sat_l[IN_WIDTH-1 : TRUNC_BITS];
    assign quantized_r = sat_r[IN_WIDTH-1 : TRUNC_BITS];

    // 6. Reconstruct the quantized output in full IN_WIDTH precision
    assign y_full_prec_l = $signed({quantized_l, {TRUNC_BITS{1'b0}}});
    assign y_full_prec_r = $signed({quantized_r, {TRUNC_BITS{1'b0}}});

    // 7. Calculate new quantization error: e(n) = y_q(n) - w(n)
    assign next_err_l = y_full_prec_l - w_l;
    assign next_err_r = y_full_prec_r - w_r;

    // 8. Synchronous update of output registers and error states on word clock (dsp_update_i)
    always_ff @(posedge clk_i or posedge rst_i) begin
        if (rst_i) begin
            left_data_o  <= '0;
            right_data_o <= '0;
            err_l        <= '0;
            err_r        <= '0;
            err2_l       <= '0;
            err2_r       <= '0;
            prev_rpdf_l  <= '0;
            prev_rpdf_r  <= '0;
            prev_sign_l  <= 1'b0;
            prev_sign_r  <= 1'b0;
            prev_big_l   <= 1'b0;
            prev_big_r   <= 1'b0;
            prev_valid   <= 1'b0;
        end else if (dsp_update_i) begin
            left_data_o  <= quantized_l;
            right_data_o <= quantized_r;
            err_l        <= next_err_l;
            err_r        <= next_err_r;
            err2_l       <= err_l;
            err2_r       <= err_r;
            prev_rpdf_l  <= $signed({1'b0, lfsr_l1[TRUNC_BITS-1:0]});
            prev_rpdf_r  <= $signed({1'b0, lfsr_r1[TRUNC_BITS-1:0]});
            prev_sign_l  <= x_l[IN_WIDTH];
            prev_sign_r  <= x_r[IN_WIDTH];
            prev_big_l   <= (x_l > 512) || (x_l < -512);
            prev_big_r   <= (x_r > 512) || (x_r < -512);
            prev_valid   <= 1'b1;
        end
    end

endmodule
