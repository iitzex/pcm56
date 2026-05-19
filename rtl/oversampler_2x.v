// ==============================================================================
// 2x Oversampling Linear Interpolator (DSP - Parametric Bit-width)
// ==============================================================================
module oversampler_2x #(
    parameter WIDTH = 24
) (
    input wire               clk_i,
    input wire               rst_i,
    input wire               frame_done_i,
    input wire               lrck_d_i,
    input wire               lrck_left_val,
    input wire [WIDTH-1:0]   left_data_i,
    input wire [WIDTH-1:0]   right_data_i,

    output wire [WIDTH-1:0]  left_data_o,
    output wire [WIDTH-1:0]  right_data_o
);

    reg [WIDTH-1:0] x_n_left = 0;
    reg [WIDTH-1:0] x_n_right = 0;
    reg [WIDTH-1:0] x_n_minus_1_left = 0;
    reg [WIDTH-1:0] x_n_minus_1_right = 0;

    always @(posedge clk_i or posedge rst_i) begin
        if (rst_i) begin
            x_n_left          <= 0;
            x_n_right         <= 0;
            x_n_minus_1_left  <= 0;
            x_n_minus_1_right <= 0;
        end else if (frame_done_i) begin
            x_n_minus_1_left  <= x_n_left;
            x_n_minus_1_right <= x_n_right;
            x_n_left          <= left_data_i;
            x_n_right         <= right_data_i;
        end
    end

    // Linear Interpolation: (x[n-1] + x[n]) / 2
    // We add an extra bit for precision during addition to avoid overflow, then shift right
    wire signed [WIDTH:0] sum_left  = $signed({x_n_minus_1_left[WIDTH-1], x_n_minus_1_left}) + $signed({x_n_left[WIDTH-1], x_n_left});
    wire signed [WIDTH:0] sum_right = $signed({x_n_minus_1_right[WIDTH-1], x_n_minus_1_right}) + $signed({x_n_right[WIDTH-1], x_n_right});

    wire [WIDTH-1:0] interp_left  = sum_left[WIDTH:1];
    wire [WIDTH-1:0] interp_right = sum_right[WIDTH:1];

    // Mux output based on current slot
    // Left slot (lrck_d_i == lrck_left_val): output original delayed sample (x[n-1])
    // Right slot (lrck_d_i != lrck_left_val): output interpolated sample ((x[n-1] + x[n]) / 2)
    assign left_data_o  = (lrck_d_i == lrck_left_val) ? x_n_minus_1_left  : interp_left;
    assign right_data_o = (lrck_d_i == lrck_left_val) ? x_n_minus_1_right : interp_right;

endmodule
