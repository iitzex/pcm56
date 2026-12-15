`timescale 1ns/1ps
// ==============================================================================
// Local Timing Generator (Clean Master Clock Domain)
// SystemVerilog (IEEE 1800-2012) — Yosys-compatible subset.
// Generates jitter-free clean BCK, LRCK, and bit count signals from MCK.
// ==============================================================================
module timing_gen #(
    parameter int MCK_PER_BCK = 4  // MCK/BCK ratio: 2=128Fs, 4=256Fs, 8=512Fs (BCK=64Fs)
) (
    input  logic       mck_i,
    input  logic       rst_mck_i,
    
    output logic       clean_bck_o = 1'b0,
    output logic       clean_bck_pos_ce_o,
    output logic       clean_bck_neg_ce_o,
    output logic [5:0] clean_bit_cnt_o = 6'd0,
    output logic       clean_lrck_o = 1'b0,
    output logic       clean_lrck_d_o = 1'b0,
    output logic       clean_frame_done_o
);

    // Divide MCK by MCK_PER_BCK to get 64Fs clean_bck.
    localparam logic [2:0] BCK_HALF_DIV = (MCK_PER_BCK / 2 - 1);
    localparam logic [5:0] RIGHT_SLOT_END = 6'd31;
    localparam logic [5:0] FRAME_END = 6'd63;

    logic [2:0] clean_bck_div = 3'd0;

    wire clean_bck_toggle = (clean_bck_div >= BCK_HALF_DIV);

    assign clean_bck_pos_ce_o = clean_bck_toggle && !clean_bck_o;
    assign clean_bck_neg_ce_o = clean_bck_toggle &&  clean_bck_o;
    assign clean_frame_done_o = clean_bck_pos_ce_o && (clean_bit_cnt_o == FRAME_END);

    always_ff @(posedge mck_i or posedge rst_mck_i) begin
        if (rst_mck_i) begin
            clean_bck_div   <= 3'd0;
            clean_bck_o     <= 1'b0;
            clean_bit_cnt_o <= 6'd0;
            clean_lrck_o    <= 1'b0;
            clean_lrck_d_o  <= 1'b0;
        end else begin
            // Toggle clean_bck every MCK_PER_BCK/2 mck_i cycles
            if (clean_bck_toggle) begin
                clean_bck_div <= 3'd0;
                clean_bck_o   <= ~clean_bck_o;

                if (clean_bck_pos_ce_o) begin
                    clean_lrck_d_o  <= clean_lrck_o;
                    clean_bit_cnt_o <= clean_bit_cnt_o + 6'd1;

                    if (clean_bit_cnt_o == RIGHT_SLOT_END) clean_lrck_o <= 1'b1;
                    if (clean_bit_cnt_o == FRAME_END)      clean_lrck_o <= 1'b0;
                end
            end else begin
                clean_bck_div <= clean_bck_div + 3'd1;
            end
        end
    end

endmodule
