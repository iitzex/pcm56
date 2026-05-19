// ==============================================================================
// Dual PCM56 DAC Serial Transmitter (Stage 2 Serializer - Parametric Width)
// ==============================================================================
module pcm56_transmitter #(
    parameter FORMAT_I2S = 1,
    parameter WIDTH      = 16  // Transmitter word width (e.g. 16, 18, 20)
) (
    input wire                 bck_i,
    input wire                 rst_i,
    input wire [WIDTH-1:0]     left_data_i,
    input wire [WIDTH-1:0]     right_data_i,
    input wire [5:0]           bit_cnt_i,
    input wire                 lrck_d_i,

    output reg                 sdo2_o = 1'b0,
    output wire                le2_o,
    output reg                 sdo3_o = 1'b0,
    output wire                le3_o
);

    // Prevent optimization warnings
    wire                       lrck_left_val = (FORMAT_I2S == 1) ? 1'b0  : 1'b1;

    // Latch Enable active range parametrized by WIDTH
    wire [5:0]                 width_val = WIDTH[5:0];
    wire                       le_active = (FORMAT_I2S == 1) ? 
                                           (bit_cnt_i >= 6'd1  && bit_cnt_i < width_val + 6'd1) : 
                                           (bit_cnt_i >= 6'd63 || bit_cnt_i < width_val + 6'd1);

    // Direct wire mapping from stable DSP Stage 1 output
    wire [WIDTH-1:0]           left_out  = left_data_i;
    wire [WIDTH-1:0]           right_out = right_data_i;

    // Negedge Domain: Serial Shift & Latch Enable Control
    reg                        le2_reg = 1'b0;
    reg                        le3_reg = 1'b0;
    reg [WIDTH-1:0]            left_shift_out = {WIDTH{1'b0}};
    reg [WIDTH-1:0]            right_shift_out = {WIDTH{1'b0}};

    always @(negedge bck_i or posedge rst_i) begin
        if (rst_i) begin
            sdo2_o          <= 1'b0;
            le2_reg         <= 1'b0;
            sdo3_o          <= 1'b0;
            le3_reg         <= 1'b0;
            left_shift_out  <= {WIDTH{1'b0}};
            right_shift_out <= {WIDTH{1'b0}};
        end else begin
            // We transmit BOTH channels synchronously during the LEFT slot (lrck_d_i == lrck_left_val)
            if (lrck_d_i == lrck_left_val) begin
                
                // 1. Load data at bit_cnt_i == 1 (falling edge) and output MSB
                if (bit_cnt_i == 6'd1) begin
                    sdo2_o          <= left_out[WIDTH-1];
                    sdo3_o          <= right_out[WIDTH-1];
                    left_shift_out  <= {left_out[WIDTH-2:0], 1'b0};
                    right_shift_out <= {right_out[WIDTH-2:0], 1'b0};
                end
                
                // 2. Serial shift from bit_cnt_i 2 to WIDTH
                else if (bit_cnt_i >= 6'd2 && bit_cnt_i <= width_val) begin
                    sdo2_o          <= left_shift_out[WIDTH-1];
                    sdo3_o          <= right_shift_out[WIDTH-1];
                    left_shift_out  <= {left_shift_out[WIDTH-2:0], 1'b0};
                    right_shift_out <= {right_shift_out[WIDTH-2:0], 1'b0};
                end
                
                // 3. Clear data lines after WIDTH bits have been transmitted
                else begin
                    sdo2_o <= 1'b0;
                    sdo3_o <= 1'b0;
                end
                
                // LE control
                le2_reg <= le_active;
                le3_reg <= le_active;
            end else begin
                // Keep interfaces idle during the Right slot (shifting is done)
                sdo2_o  <= 1'b0;
                sdo3_o  <= 1'b0;
                le2_reg <= 1'b0;
                le3_reg <= 1'b0;
            end
        end
    end

    assign le2_o = le2_reg;
    assign le3_o = le3_reg;

endmodule
