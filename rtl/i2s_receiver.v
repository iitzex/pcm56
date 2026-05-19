// ==============================================================================
// I2S / Left-Justified Audio Receiver (Capture Stage 0 - Parametric Word Length)
// ==============================================================================
module i2s_receiver #(
    parameter FORMAT_I2S = 1,
    parameter WIDTH      = 24  // Target capture resolution (e.g. 16, 18, 20, 24)
) (
    input wire               bck_i,
    input wire               rst_i,
    input wire               lrck_i,
    input wire               data_i,

    output reg [WIDTH-1:0]   left_data_o = 0,
    output reg [WIDTH-1:0]   right_data_o = 0,
    output reg               frame_done_o = 1'b0,
    output reg [5:0]         bit_cnt_o = 6'd0,
    output reg               lrck_d_o = 1'b0
);

    // Compile-time constants for window capturing based on format and width
    localparam LRCK_LEFT_VAL = (FORMAT_I2S == 1) ? 1'b0 : 1'b1;
    localparam SAMPLE_START  = (FORMAT_I2S == 1) ? 6'd2 : 6'd1;
    localparam SAMPLE_END    = SAMPLE_START + WIDTH[5:0] - 6'd1;
    localparam SAMPLE_LOAD   = SAMPLE_START + WIDTH[5:0];

    reg [WIDTH-1:0]          left_buf = 0;
    reg [WIDTH-1:0]          right_buf = 0;
    reg                      data_reg = 1'b0; // Align data path latency with LRCK state delay

    always @(posedge bck_i or posedge rst_i) begin
        if (rst_i) begin
            lrck_d_o     <= 1'b0;
            bit_cnt_o    <= 6'd0;
            data_reg     <= 1'b0;
            left_buf     <= 0;
            right_buf    <= 0;
            left_data_o  <= 0;
            right_data_o <= 0;
            frame_done_o <= 1'b0;
        end else begin
            lrck_d_o <= lrck_i;
            data_reg <= data_i;
            
            // Frame bit counter
            if (lrck_i != lrck_d_o) begin
                bit_cnt_o <= 6'd1;
            end else if (bit_cnt_o < 6'd63) begin
                bit_cnt_o <= bit_cnt_o + 6'd1;
            end

            // 1. Buffer Input Data into Shift Registers (aligned with data_reg)
            if (bit_cnt_o >= SAMPLE_START && bit_cnt_o <= SAMPLE_END) begin
                if (lrck_d_o == LRCK_LEFT_VAL)
                    left_buf <= {left_buf[WIDTH-2:0], data_reg};
                else
                    right_buf <= {right_buf[WIDTH-2:0], data_reg};
            end

            // 2. Detect Frame Completion & Latch Outputs
            frame_done_o <= (lrck_i == lrck_d_o && bit_cnt_o == SAMPLE_LOAD && lrck_d_o != LRCK_LEFT_VAL);
            if (lrck_i == lrck_d_o && bit_cnt_o == SAMPLE_LOAD && lrck_d_o != LRCK_LEFT_VAL) begin
                left_data_o  <= left_buf;
                right_data_o <= right_buf;
            end
        end
    end

endmodule
