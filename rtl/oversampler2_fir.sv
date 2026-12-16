`timescale 1ns/1ps
// ==============================================================================
// Second-Stage Half-Band FIR Oversampler (88.2k -> 176.4k, for OS_FACTOR=4)
//
// 23-tap linear-phase half-band, weighted least squares (same method as
// sim/design_fir_coeffs.py): passband 0..20 kHz ripple -0.00004..+0.00002 dB,
// stopband from 68.2 kHz max -106.4 dB (Q1.23 coefficients). The wide
// transition band (20k -> 68.2k) is why 23 taps suffice; this stage never
// limits the cascade (stage 1 A127 stopband is -89.3 dB).
//
// Polyphase: phase 1 is the half-band center tap = input delayed 5 samples;
// phase 0 is 12 MAC steps. Per input sample (trigger_i pulse, input held
// stable that cycle) the raw output register presents phase1 then phase0:
//   - at the trigger edge, output <= history[4] (pre-shift) = x[m-5]
//   - ~13 MCK cycles later, output <= phase0 MAC result
// WARNING: that raw order is NOT stream order. As with stage 1,
// y[2m] = phase0(m) comes before y[2m+1] = phase1(m); sampling the raw
// register phase1-first swaps every adjacent pair. i2s_top OS4 holds
// phase1 for one output slot and muxes it in after phase0 (dsp_update
// bit_cnt 1/17/33/49, triggers at bit_cnt 0/32 pos_ce; see i2s_top).
// ==============================================================================
module oversampler2_fir #(
    parameter int WIDTH = 24
) (
    input  logic             clk_i,
    input  logic             rst_i,
    input  logic             trigger_i,
    input  logic [WIDTH-1:0] left_data_i,
    input  logic [WIDTH-1:0] right_data_i,
    output logic [WIDTH-1:0] left_data_o = '0,
    output logic [WIDTH-1:0] right_data_o = '0
);

    // Phase-0 coefficients Q1.23 (h[0],h[2],...,h[22] of the 23-tap HB;
    // full h = [-3914,0,32916,0,-147712,0,477531,0,-1341425,0,5176900,
    //           8388608,5176900,0,-1341425,0,477531,0,-147712,0,32916,0,-3914])
    function automatic logic signed [24:0] coeff_p0;
        input logic [3:0] idx;
        case (idx)
            4'd0:  coeff_p0 = 25'sd0 - 25'sd3914;
            4'd1:  coeff_p0 = 25'sd32916;
            4'd2:  coeff_p0 = 25'sd0 - 25'sd147712;
            4'd3:  coeff_p0 = 25'sd477531;
            4'd4:  coeff_p0 = 25'sd0 - 25'sd1341425;
            4'd5:  coeff_p0 = 25'sd5176900;
            4'd6:  coeff_p0 = 25'sd5176900;
            4'd7:  coeff_p0 = 25'sd0 - 25'sd1341425;
            4'd8:  coeff_p0 = 25'sd477531;
            4'd9:  coeff_p0 = 25'sd0 - 25'sd147712;
            4'd10: coeff_p0 = 25'sd32916;
            4'd11: coeff_p0 = 25'sd0 - 25'sd3914;
            default: coeff_p0 = 25'sd0;
        endcase
    endfunction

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

    // Shift-register history, hist[0] = newest captured sample.
    logic [WIDTH-1:0] hist_l [0:11];
    logic [WIDTH-1:0] hist_r [0:11];
    initial begin
        for (int i = 0; i < 12; i++) begin
            hist_l[i] = '0;
            hist_r[i] = '0;
        end
    end

    logic [3:0]          mac_step = 4'd0;
    logic                mac_active = 1'b0;
    logic signed [55:0]  accum_l = 56'd0, accum_r = 56'd0;

    wire signed [24:0] coeff_cur = coeff_p0(mac_step);

    always_ff @(posedge clk_i or posedge rst_i) begin
        if (rst_i) begin
            mac_step     <= 4'd0;
            mac_active   <= 1'b0;
            accum_l      <= 56'd0;
            accum_r      <= 56'd0;
            left_data_o  <= '0;
            right_data_o <= '0;
            for (int i = 0; i < 12; i++) begin
                hist_l[i] <= '0;
                hist_r[i] <= '0;
            end
        end else if (trigger_i) begin
            // Capture new sample; phase1 output = x[m-5] = hist[4] pre-shift.
            for (int i = 11; i > 0; i--) begin
                hist_l[i] <= hist_l[i-1];
                hist_r[i] <= hist_r[i-1];
            end
            hist_l[0]    <= left_data_i;
            hist_r[0]    <= right_data_i;
            left_data_o  <= hist_l[4];
            right_data_o <= hist_r[4];
            mac_step     <= 4'd0;
            mac_active   <= 1'b1;
            accum_l      <= 56'd0;
            accum_r      <= 56'd0;
        end else if (mac_active) begin
            if (mac_step < 4'd12) begin
                accum_l  <= accum_l + 56'($signed(hist_l[mac_step]) *
                                          $signed(coeff_cur));
                accum_r  <= accum_r + 56'($signed(hist_r[mac_step]) *
                                          $signed(coeff_cur));
                mac_step <= mac_step + 4'd1;
            end else begin
                left_data_o  <= sat_trunc(accum_l);
                right_data_o <= sat_trunc(accum_r);
                mac_active   <= 1'b0;
                mac_step     <= 4'd0;
            end
        end
    end

endmodule
