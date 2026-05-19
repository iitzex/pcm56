// ==============================================================================
// Audio DSP Processing Unit (DSP Stage 1 - Parametric Bit-width Precision)
// ==============================================================================
module audio_dsp #(
    parameter IN_WIDTH  = 24,
    parameter OUT_WIDTH = 16
) (
    input wire                 clk_i,
    input wire                 rst_i,
    input wire                 frame_done_i,
    input wire [IN_WIDTH-1:0]  left_data_i,
    input wire [IN_WIDTH-1:0]  right_data_i,

    output reg [OUT_WIDTH-1:0] left_data_o = {OUT_WIDTH{1'b0}},
    output reg [OUT_WIDTH-1:0] right_data_o = {OUT_WIDTH{1'b0}}
);

    reg [IN_WIDTH-1:0]         left_stage0 = {IN_WIDTH{1'b0}};
    reg [IN_WIDTH-1:0]         right_stage0 = {IN_WIDTH{1'b0}};
    reg [IN_WIDTH-1:0]         left_stage1 = {IN_WIDTH{1'b0}};
    reg [IN_WIDTH-1:0]         right_stage1 = {IN_WIDTH{1'b0}};

    always @(posedge clk_i or posedge rst_i) begin
        if (rst_i) begin
            left_stage0  <= {IN_WIDTH{1'b0}};
            right_stage0 <= {IN_WIDTH{1'b0}};
            left_stage1  <= {IN_WIDTH{1'b0}};
            right_stage1 <= {IN_WIDTH{1'b0}};
            left_data_o  <= {OUT_WIDTH{1'b0}};
            right_data_o <= {OUT_WIDTH{1'b0}};
        end else begin
            if (frame_done_i) begin
                // Stage 0: Capture Raw Input Frame Buffer
                left_stage0  <= left_data_i;
                right_stage0 <= right_data_i;

                // Stage 1: DSP Pipeline Core (retains high-bit width for internal precision)
                left_stage1  <= left_stage0;
                right_stage1 <= right_stage0;

                // Stage 1 Output: Truncate top bits for transmission
                left_data_o  <= left_stage1[IN_WIDTH-1 : IN_WIDTH-OUT_WIDTH];
                right_data_o <= right_stage1[IN_WIDTH-1 : IN_WIDTH-OUT_WIDTH];
            end
        end
    end

endmodule
