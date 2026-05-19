// ==============================================================================
// Audio DSP Processing Unit (DSP Stage 1 - Parametric Bit-width Precision)
// ==============================================================================
module audio_dsp #(
    parameter IN_WIDTH  = 24,
    parameter OUT_WIDTH = 16
) (
    input wire                 clk_i,
    input wire                 rst_i,
    input wire                 dsp_update_i,
    input wire [IN_WIDTH-1:0]  left_data_i,
    input wire [IN_WIDTH-1:0]  right_data_i,

    output reg [OUT_WIDTH-1:0] left_data_o = 0,
    output reg [OUT_WIDTH-1:0] right_data_o = 0
);

    // 32-bit free-running Galois LFSR for TPDF Dither Generation
    // Clocked at full speed to completely decorrelate from the audio sample rate
    reg [31:0] lfsr_l = 32'hACE1ACE1;
    reg [31:0] lfsr_r = 32'h12345678;

    always @(posedge clk_i or posedge rst_i) begin
        if (rst_i) begin
            lfsr_l <= 32'hACE1ACE1;
            lfsr_r <= 32'h12345678;
        end else begin
            lfsr_l <= {lfsr_l[30:0], 1'b0} ^ (lfsr_l[31] ? 32'h80200003 : 32'd0);
            lfsr_r <= {lfsr_r[30:0], 1'b0} ^ (lfsr_r[31] ? 32'h80200003 : 32'd0);
        end
    end

    // TPDF Noise: difference of two independent RPDF variables, centered at zero.
    localparam TRUNC_BITS = IN_WIDTH - OUT_WIDTH;
    wire signed [TRUNC_BITS:0] dither_l =
        $signed({1'b0, lfsr_l[TRUNC_BITS-1 : 0]}) -
        $signed({1'b0, lfsr_l[TRUNC_BITS*2-1 : TRUNC_BITS]});
    wire signed [TRUNC_BITS:0] dither_r =
        $signed({1'b0, lfsr_r[TRUNC_BITS-1 : 0]}) -
        $signed({1'b0, lfsr_r[TRUNC_BITS*2-1 : TRUNC_BITS]});
    wire signed [IN_WIDTH:0] dither_l_ext = {{(IN_WIDTH-TRUNC_BITS){dither_l[TRUNC_BITS]}}, dither_l};
    wire signed [IN_WIDTH:0] dither_r_ext = {{(IN_WIDTH-TRUNC_BITS){dither_r[TRUNC_BITS]}}, dither_r};

    // Pipeline Stage Register Definitions
    reg [IN_WIDTH-1:0]         left_stage0 = 0;
    reg [IN_WIDTH-1:0]         right_stage0 = 0;
    reg [IN_WIDTH-1:0]         left_stage1 = 0;
    reg [IN_WIDTH-1:0]         right_stage1 = 0;

    // Saturation Logic to prevent wrap-around overflow
    wire signed [IN_WIDTH:0] MAX_VAL = (1 << (IN_WIDTH-1)) - 1;
    wire signed [IN_WIDTH:0] MIN_VAL = -(1 << (IN_WIDTH-1));

    // Sign-extend dither to sample width and do signed addition.
    wire signed [IN_WIDTH:0] sum_l = $signed({left_stage0[IN_WIDTH-1], left_stage0}) + dither_l_ext;
    wire signed [IN_WIDTH:0] sum_r = $signed({right_stage0[IN_WIDTH-1], right_stage0}) + dither_r_ext;

    wire [IN_WIDTH-1:0] sat_l = (sum_l > MAX_VAL) ? MAX_VAL[IN_WIDTH-1:0] :
                                (sum_l < MIN_VAL) ? MIN_VAL[IN_WIDTH-1:0] : sum_l[IN_WIDTH-1:0];
    wire [IN_WIDTH-1:0] sat_r = (sum_r > MAX_VAL) ? MAX_VAL[IN_WIDTH-1:0] :
                                (sum_r < MIN_VAL) ? MIN_VAL[IN_WIDTH-1:0] : sum_r[IN_WIDTH-1:0];

    // 3-Stage DSP Pipeline
    always @(posedge clk_i or posedge rst_i) begin
        if (rst_i) begin
            left_stage0  <= 0;
            right_stage0 <= 0;
            left_stage1  <= 0;
            right_stage1 <= 0;
            left_data_o  <= 0;
            right_data_o <= 0;
        end else if (dsp_update_i) begin
            // Stage 0: Capture Raw Input Frame Buffer
            left_stage0  <= left_data_i;
            right_stage0 <= right_data_i;

            // Stage 1: Add TPDF Dither with Saturation Protection
            left_stage1  <= sat_l;
            right_stage1 <= sat_r;

            // Stage 2 Output: Truncate top bits for transmission (16-bit)
            left_data_o  <= left_stage1[IN_WIDTH-1 : TRUNC_BITS];
            right_data_o <= right_stage1[IN_WIDTH-1 : TRUNC_BITS];
        end
    end

endmodule
