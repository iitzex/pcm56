`timescale 1ns/1ps
// ==============================================================================
// Dual PCM56 DAC Serial Transmitter (Stage 2 Serializer - Parametric Width)
// SystemVerilog (IEEE 1800-2012) — Yosys-compatible subset.
// Serializes parallel audio words into PCM56-compatible SPI/serial bitstream.
// Supports both negedge shifting and positive-edge clock-enabled shifting.
// ==============================================================================
module pcm56_transmitter #(
    parameter int FORMAT_I2S = 1,
    parameter int ENABLE_OS  = 0,
    parameter int WIDTH      = 16, // Transmitter word width (e.g. 16, 18, 20)
    parameter int USE_CLOCK_ENABLE = 0
) (
    input  logic             clk_i,
    input  logic             rst_i,
    input  logic             shift_ce_i,
    input  logic [WIDTH-1:0] left_data_i,
    input  logic [WIDTH-1:0] right_data_i,
    input  logic [5:0]       bit_cnt_i,
    input  logic             lrck_d_i,

    output logic             sdo2_o = 1'b0,
    output logic             le2_o = 1'b0,
    output logic             sdo3_o = 1'b0,
    output logic             le3_o = 1'b0
);

    // Compile-time format configuration
    localparam logic LRCK_LEFT_VAL = (FORMAT_I2S == 1) ? 1'b0 : 1'b1;

    // Non-OS window start: I2S→bit 1, LJ+FIFO→bit 33, LJ+nonFIFO→bit 1
    localparam logic [5:0] NOS_START = (!FORMAT_I2S && USE_CLOCK_ENABLE) ? 6'd33 : 6'd1;

    wire transmit_slot = (ENABLE_OS == 1) ? 1'b1 : (lrck_d_i == LRCK_LEFT_VAL);

    // serial_active: OS→two windows, non-OS→single window gated by transmit_slot
    wire serial_active = (ENABLE_OS) ?
        ((bit_cnt_i >=  6'd1)  && (bit_cnt_i <  6'd1  + WIDTH[5:0])) ||
        ((bit_cnt_i >= 6'd33)  && (bit_cnt_i < 6'd33  + WIDTH[5:0]))  :
        transmit_slot && (bit_cnt_i >= NOS_START) && (bit_cnt_i < NOS_START + WIDTH[5:0]);

    // load_word: start of each transmission window
    wire load_word = (ENABLE_OS) ?
        (bit_cnt_i ==  6'd1) || (bit_cnt_i == 6'd33) :
        (bit_cnt_i == NOS_START);

    // le_active: WIDTH-bit window(s) matching serial_active. In OS mode both
    // windows (bit 1 and bit 33) need LE regardless of format; using
    // NOS_START for the first window broke LJ+OS (NOS_START=33 there, so LE
    // pulsed only once per frame and the phase-1 sample never latched).
    wire le_active = (ENABLE_OS) ?
        ((bit_cnt_i >=  6'd1)  && (bit_cnt_i <  6'd1  + WIDTH[5:0])) ||
        ((bit_cnt_i >= 6'd33)  && (bit_cnt_i < 6'd33 + WIDTH[5:0]))  :
        ((bit_cnt_i >= NOS_START) && (bit_cnt_i < NOS_START + WIDTH[5:0]));

    logic [WIDTH-1:0] left_shift_out = '0;
    logic [WIDTH-1:0] right_shift_out = '0;

    generate
        if (USE_CLOCK_ENABLE) begin : gen_ce_tx
            always_ff @(posedge clk_i or posedge rst_i) begin
                if (rst_i) begin
                    sdo2_o          <= 1'b0;
                    le2_o           <= 1'b0;
                    sdo3_o          <= 1'b0;
                    le3_o           <= 1'b0;
                    left_shift_out  <= '0;
                    right_shift_out <= '0;
                end else if (shift_ce_i) begin
                    // Transmit BOTH channels synchronously during the active slot
                    if (serial_active) begin
                        sdo2_o          <= load_word ? left_data_i[WIDTH-1]  : left_shift_out[WIDTH-1];
                        sdo3_o          <= load_word ? right_data_i[WIDTH-1] : right_shift_out[WIDTH-1];
                        left_shift_out  <= load_word ? {left_data_i[WIDTH-2:0], 1'b0}  : {left_shift_out[WIDTH-2:0], 1'b0};
                        right_shift_out <= load_word ? {right_data_i[WIDTH-2:0], 1'b0} : {right_shift_out[WIDTH-2:0], 1'b0};
                    end else begin
                        sdo2_o <= 1'b0;
                        sdo3_o <= 1'b0;
                    end

                    // Drive Latch Enable
                    le2_o <= transmit_slot && le_active;
                    le3_o <= transmit_slot && le_active;
                end
            end
        end else begin : gen_negedge_tx
            // Negedge Domain: Serial Shift & Latch Enable Control
            always_ff @(negedge clk_i or posedge rst_i) begin
                if (rst_i) begin
                    sdo2_o          <= 1'b0;
                    le2_o           <= 1'b0;
                    sdo3_o          <= 1'b0;
                    le3_o           <= 1'b0;
                    left_shift_out  <= '0;
                    right_shift_out <= '0;
                end else begin
                    // Transmit BOTH channels synchronously during the active slot
                    if (serial_active) begin
                        sdo2_o          <= load_word ? left_data_i[WIDTH-1]  : left_shift_out[WIDTH-1];
                        sdo3_o          <= load_word ? right_data_i[WIDTH-1] : right_shift_out[WIDTH-1];
                        left_shift_out  <= load_word ? {left_data_i[WIDTH-2:0], 1'b0}  : {left_shift_out[WIDTH-2:0], 1'b0};
                        right_shift_out <= load_word ? {right_data_i[WIDTH-2:0], 1'b0} : {right_shift_out[WIDTH-2:0], 1'b0};
                    end else begin
                        sdo2_o <= 1'b0;
                        sdo3_o <= 1'b0;
                    end

                    // Drive Latch Enable
                    le2_o <= transmit_slot && le_active;
                    le3_o <= transmit_slot && le_active;
                end
            end
        end
    endgenerate

endmodule
