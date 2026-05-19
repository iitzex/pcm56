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
    // Galois Linear Feedback Shift Registers (LFSRs)
    // --------------------------------------------------------------------------
    logic [31:0] lfsr_l = 32'hACE1ACE1;
    logic [31:0] lfsr_r = 32'h12345678;

    always_ff @(posedge clk_i or posedge rst_i) begin
        if (rst_i) begin
            lfsr_l <= 32'hACE1ACE1;
            lfsr_r <= 32'h12345678;
        end else begin
            // Galois shift step with characteristic polynomial tap mask 0x80200003
            lfsr_l <= {lfsr_l[30:0], 1'b0} ^ (lfsr_l[31] ? 32'h80200003 : 32'd0);
            lfsr_r <= {lfsr_r[30:0], 1'b0} ^ (lfsr_r[31] ? 32'h80200003 : 32'd0);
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
    
    assign dither_l = $signed({1'b0, lfsr_l[TRUNC_BITS-1 : 0]}) -
                     $signed({1'b0, lfsr_l[TRUNC_BITS*2-1 : TRUNC_BITS]});
    
    assign dither_r = $signed({1'b0, lfsr_r[TRUNC_BITS-1 : 0]}) -
                     $signed({1'b0, lfsr_r[TRUNC_BITS*2-1 : TRUNC_BITS]});

    // Sign extension of the dither variables to the dynamic range of inputs
    logic signed [IN_WIDTH:0] dither_l_ext;
    logic signed [IN_WIDTH:0] dither_r_ext;
    
    assign dither_l_ext = {{(IN_WIDTH-TRUNC_BITS){dither_l[TRUNC_BITS]}}, dither_l};
    assign dither_r_ext = {{(IN_WIDTH-TRUNC_BITS){dither_r[TRUNC_BITS]}}, dither_r};

    // --------------------------------------------------------------------------
    // 3-Stage DSP Processing Pipeline Registers
    // --------------------------------------------------------------------------
    logic [IN_WIDTH-1:0] left_stage0 = '0;
    logic [IN_WIDTH-1:0] right_stage0 = '0;
    logic [IN_WIDTH-1:0] left_stage1 = '0;
    logic [IN_WIDTH-1:0] right_stage1 = '0;

    // Signed summation adding dither
    logic signed [IN_WIDTH:0] sum_l;
    logic signed [IN_WIDTH:0] sum_r;
    
    assign sum_l = $signed({left_stage0[IN_WIDTH-1], left_stage0}) + dither_l_ext;
    assign sum_r = $signed({right_stage0[IN_WIDTH-1], right_stage0}) + dither_r_ext;

    // Saturation protection multiplexers
    logic [IN_WIDTH-1:0] sat_l;
    logic [IN_WIDTH-1:0] sat_r;
    
    assign sat_l = (sum_l > MAX_VAL) ? MAX_VAL[IN_WIDTH-1:0] :
                   (sum_l < MIN_VAL) ? MIN_VAL[IN_WIDTH-1:0] : sum_l[IN_WIDTH-1:0];
                   
    assign sat_r = (sum_r > MAX_VAL) ? MAX_VAL[IN_WIDTH-1:0] :
                   (sum_r < MIN_VAL) ? MIN_VAL[IN_WIDTH-1:0] : sum_r[IN_WIDTH-1:0];

    // Pipeline Stage updates on synchronous update request (word frequency)
    always_ff @(posedge clk_i or posedge rst_i) begin
        if (rst_i) begin
            left_stage0  <= '0;
            right_stage0 <= '0;
            left_stage1  <= '0;
            right_stage1 <= '0;
            left_data_o  <= '0;
            right_data_o <= '0;
        end else if (dsp_update_i) begin
            // Stage 0: Capture raw audio from oversampler or input stage
            left_stage0  <= left_data_i;
            right_stage0 <= right_data_i;

            // Stage 1: Add decorrelated TPDF dither and apply signed saturation
            left_stage1  <= sat_l;
            right_stage1 <= sat_r;

            // Stage 2: Perform final LSB truncation and output word to transmitter
            left_data_o  <= left_stage1[IN_WIDTH-1 : TRUNC_BITS];
            right_data_o <= right_stage1[IN_WIDTH-1 : TRUNC_BITS];
        end
    end

endmodule
