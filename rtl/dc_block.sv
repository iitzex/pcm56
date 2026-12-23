`timescale 1ns/1ps
// ==============================================================================
// DC Blocker (software-only improvement, default bypassed)
//
// First-order DC estimator + subtraction at the input frame rate:
//   dc_est += (x - dc_est) >>> shift_i      (per channel)
//   y       = x - dc_est
// shift=12 at 44.1 kHz gives fc ~ 44.1k/(2pi*4096) ~ 1.7 Hz, far below the
// audio band; shift=10 -> ~6.9 Hz, shift=14 -> ~0.43 Hz. A source DC offset
// otherwise shifts the PCM56 operating point off bipolar zero, making the
// major-carry step asymmetric and wasting headroom; removing it digitally
// costs nothing analog-side (unlike dynamic bias, no analog subtraction is
// needed because the desired DC at the DAC is exactly zero).
//
// The estimator tracks the input even while bypassed, so enabling mid-stream
// does not produce a settling transient. Bypass (en_i=0) is a pure mux:
// output is bit-identical to the input.
// ==============================================================================
module dc_block (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        update_i,     // one pulse per input frame
    input  logic        en_i,
    input  logic [4:0]  shift_i,
    input  logic [23:0] left_data_i,
    input  logic [23:0] right_data_i,
    output logic [23:0] left_data_o,
    output logic [23:0] right_data_o
);

    // Estimator state with 8 fractional bits below the 24-bit sample so
    // small DC offsets still converge (deadband < 1/256 of a 24-bit LSB).
    logic signed [31:0] dc_l = '0;
    logic signed [31:0] dc_r = '0;

    wire signed [31:0] x_l = $signed({left_data_i, 8'b0});
    wire signed [31:0] x_r = $signed({right_data_i, 8'b0});

    // 33-bit differences: x and dc_est can sit at opposite full-scale
    // extremes (e.g. estimator converged to +FS DC, input steps to -FS),
    // where x-dc_est exceeds signed 32 bits. The former 32-bit subtraction
    // wrapped to the opposite sign instead of saturating; widening makes
    // sat24 below see the true value and clip correctly. Estimator update
    // saturates back into 32 bits for the same reason (small shift_i).
    wire signed [32:0] diff_l = {x_l[31], x_l} - {dc_l[31], dc_l};
    wire signed [32:0] diff_r = {x_r[31], x_r} - {dc_r[31], dc_r};

    function automatic logic signed [31:0] sat32(input logic signed [32:0] v);
        if (v > 33'sd2147483647)
            sat32 = 32'sh7FFF_FFFF;
        else if (v < -33'sd2147483648)
            sat32 = -32'sd2147483648;
        else
            sat32 = v[31:0];
    endfunction

    always_ff @(posedge clk_i or posedge rst_i) begin
        if (rst_i) begin
            dc_l <= '0;
            dc_r <= '0;
        end else if (update_i) begin
            dc_l <= sat32($signed({dc_l[31], dc_l}) + (diff_l >>> shift_i));
            dc_r <= sat32($signed({dc_r[31], dc_r}) + (diff_r >>> shift_i));
        end
    end

    wire signed [32:0] y_l = diff_l;
    wire signed [32:0] y_r = diff_r;

    // Saturate back to 24 bits (DC removal can push a full-scale peak
    // 1 DC-offset beyond range; clipping here is preferable to wraparound).
    function automatic logic [23:0] sat24(input logic signed [32:0] v);
        if (v > 33'sd2147483392)       // (2^23-1) << 8
            sat24 = 24'h7FFFFF;
        else if (v < -33'sd2147483648) // -(2^23) << 8
            sat24 = 24'h800000;
        else
            sat24 = v[31:8];
    endfunction

    assign left_data_o  = en_i ? sat24(y_l) : left_data_i;
    assign right_data_o = en_i ? sat24(y_r) : right_data_i;

endmodule
