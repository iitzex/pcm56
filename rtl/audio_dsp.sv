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

    output logic [OUT_WIDTH-1:0] left_data_o = '0,
    output logic [OUT_WIDTH-1:0] right_data_o = '0
);

    // --------------------------------------------------------------------------
    // Galois Linear Feedback Shift Registers (LFSRs) - Dual Coprime Generators
    // --------------------------------------------------------------------------
    logic [31:0] lfsr_l1 = 32'hACE1ACE1;
    logic [30:0] lfsr_l2 = 'h5A5A5A5A;
    logic [28:0] lfsr_r1 = 'h12345678;
    logic [24:0] lfsr_r2 = 'h1ABCDEF;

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

    // Sign extension of the dither variables to the dynamic range of inputs
    logic signed [IN_WIDTH:0] dither_l_ext;
    logic signed [IN_WIDTH:0] dither_r_ext;
    
    assign dither_l_ext = {{(IN_WIDTH-TRUNC_BITS){dither_l[TRUNC_BITS]}}, dither_l};
    assign dither_r_ext = {{(IN_WIDTH-TRUNC_BITS){dither_r[TRUNC_BITS]}}, dither_r};

    // --------------------------------------------------------------------------
    // 1st-Order Error Feedback Noise Shaper
    // --------------------------------------------------------------------------
    // Delayed error registers for 1st-order noise shaping
    logic signed [IN_WIDTH:0] err_l = '0;
    logic signed [IN_WIDTH:0] err_r = '0;

    // Combinatorial signals for the noise shaper feedback loop
    logic signed [IN_WIDTH:0] x_l, x_r;
    logic signed [IN_WIDTH:0] w_l, w_r;
    logic signed [IN_WIDTH:0] y_full_l, y_full_r;
    logic signed [IN_WIDTH:0] sat_l, sat_r;
    logic [OUT_WIDTH-1:0]     quantized_l, quantized_r;
    logic signed [IN_WIDTH:0] y_full_prec_l, y_full_prec_r;
    logic signed [IN_WIDTH:0] next_err_l, next_err_r;

    // 1. Inputs sign-extended to 25 bits
    assign x_l = $signed({left_data_i[IN_WIDTH-1], left_data_i});
    assign x_r = $signed({right_data_i[IN_WIDTH-1], right_data_i});

    // 2. Subtract last error (Error Feedback)
    assign w_l = x_l - err_l;
    assign w_r = x_r - err_r;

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
        end else if (dsp_update_i) begin
            left_data_o  <= quantized_l;
            right_data_o <= quantized_r;
            err_l        <= next_err_l;
            err_r        <= next_err_r;
        end
    end

endmodule
