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
    // Oversampling factor: 0 = legacy (ENABLE_OS ? 2 : 1), 1 = NOS,
    // 2 = OS2 (two 16-BCK windows), 4 = OS4 (four back-to-back 16-BCK
    // windows at the same 64Fs BCK; WIDTH must be 16).
    parameter int OS_FACTOR  = 0,
    // OS4 only: 1 = LE low for 2 BCK (high 14) instead of the datasheet
    // minimum low 1 BCK (high 15), for on-board A/B.
    parameter int OS4_LE_LOW2 = 0,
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
    localparam int OS_FACTOR_EFF = (OS_FACTOR == 0) ?
                                   (ENABLE_OS ? 2 : 1) : OS_FACTOR;
    localparam logic USE_OS  = (OS_FACTOR_EFF >= 2);
    localparam logic USE_OS4 = (OS_FACTOR_EFF == 4);

    // OS4 packs four 16-bit words into the 64-BCK frame; any other WIDTH
    // cannot tile the frame. Fail elaboration instead of silently
    // producing a broken LE/SDO pattern.
    generate
        if (USE_OS4 && WIDTH != 16) begin : gen_os4_width_guard
            os4_requires_width16 u_guard ();
        end
    endgenerate

    // Non-OS window start: I2S→bit 1, LJ+FIFO→bit 33, LJ+nonFIFO→bit 1
    localparam logic [5:0] NOS_START = (!FORMAT_I2S && USE_CLOCK_ENABLE) ? 6'd33 : 6'd1;

    wire transmit_slot = USE_OS ? 1'b1 : (lrck_d_i == LRCK_LEFT_VAL);

    // Window decode. SDO/LE registers update on the BCK negedge CE, so a
    // word loaded at bit_cnt W is presented mid-BCK W and its bits are
    // clocked into the PCM56 on the BCK rising edges starting bit_cnt
    // W+1 .. W+16 (LSB on the W+16 edge).
    //   OS2: windows at W=1,33 (16-BCK gaps between them).
    //   OS4: windows at W=1,17,33,49, i.e. bit_cnt[3:0]==1; the windows
    //        tile the whole frame (W=49 wraps through bit_cnt 0), so
    //        serial_active is constant and SDO never idles.
    // serial_active: OS→windows above, non-OS→single window gated by
    // transmit_slot.
    wire serial_active = USE_OS4 ? 1'b1 :
        USE_OS ?
        ((bit_cnt_i >=  6'd1)  && (bit_cnt_i <  6'd1  + WIDTH[5:0])) ||
        ((bit_cnt_i >= 6'd33)  && (bit_cnt_i < 6'd33  + WIDTH[5:0]))  :
        transmit_slot && (bit_cnt_i >= NOS_START) && (bit_cnt_i < NOS_START + WIDTH[5:0]);

    // load_word: start of each transmission window
    wire load_word = USE_OS4 ? (bit_cnt_i[3:0] == 4'd1) :
        USE_OS ?
        (bit_cnt_i ==  6'd1) || (bit_cnt_i == 6'd33) :
        (bit_cnt_i == NOS_START);

    // le_active: WIDTH-bit window(s) matching serial_active. In OS mode both
    // windows (bit 1 and bit 33) need LE regardless of format; using
    // NOS_START for the first window broke LJ+OS (NOS_START=33 there, so LE
    // pulsed only once per frame and the phase-1 sample never latched).
    //
    // OS4 LE is different: the windows tile the frame, so a WIDTH-wide
    // le_active would never fall. LE must fall after the LSB clock
    // (rising edge starting bit_cnt W+16) and before the next MSB clock
    // (W+17), and stay low >= 1 clock cycle (datasheet minimum; the
    // next MSB is therefore clocked in while LE is still low, which the
    // datasheet timing notes explicitly allow: LE "must remain low
    // until after the first clock of the next data word stream").
    // Registered on the negedge CE, that is: le low for the update at
    // bit_cnt W+16 (bit_cnt[3:0]==1, the next window's load point),
    // high for the other 15 updates. Latch spacing is exactly 16 BCK,
    // LE high 15 BCK / low 1 BCK. OS4_LE_LOW2 also drops the W+17
    // update (high 14 / low 2) for on-board A/B.
    wire le_active = USE_OS4 ?
        (bit_cnt_i[3:0] != 4'd1) &&
        (!OS4_LE_LOW2 || (bit_cnt_i[3:0] != 4'd2)) :
        USE_OS ?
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
