`timescale 1ns/1ps
// ==============================================================================
// Calibration Register File (software-only DAC compensation framework)
//
// Holds every runtime-tunable compensation coefficient for the PCM56
// frontend. All defaults are neutral: with the reset/parameter defaults the
// datapath is bit-identical to the pre-calibration design. Values are meant
// to be filled in after bench measurement of a specific PCM56 pair (sign-
// offset / gain / glitch terms are per-chip and per-channel; guessing them
// can make THD worse -- see docs/software-only.md).
//
// Write port: single-cycle we with addr/data (24-bit payload). In HIL builds
// the write is driven by rtl/jtagg_calib_loader.sv from ecp5-JTAGG ER2
// reserved writes (0x60 start + 4 x 7-bit chunks); the plain top ties we=0
// so calibration coefficients are build-time presets only.
//
// Register map (addr : payload):
//   0 CTRL        [0] comp_en  [1] glitch_en  [2] xfade_en  [3] dc_en
//   1 OFF_L       s16 Q8.8 LSB16  sign-offset comp (E/2, see audio_dsp)
//   2 OFF_R       s16 Q8.8 LSB16
//   3 GAIN_POS_L  s16, unit 2^-20 relative (~0.954 ppm)
//   4 GAIN_NEG_L  s16
//   5 GAIN_POS_R  s16
//   6 GAIN_NEG_R  s16
//   7 GLITCH_L    s16 Q8.8 LSB16  zero-crossing pulse comp amplitude
//   8 GLITCH_R    s16 Q8.8 LSB16
//   9 DITHER_NS   [8:0] dither_scale Q8 (256 = 1.0), [17:9] ns_coeff Q8
//  10 XFADE_LOG2  [2:0] crossfade length exponent (0=off, 4=16 frames)
//  11 DC_SHIFT    [4:0] DC-blocker estimator shift (fc ~ Fs/(2pi*2^shift))
//  12 NS2_EN      [0] 1 = soft 2nd-order NS + HPDF dither (default on;
//                     model +1.0..2.5 dB SINAD, sim/thd_sinad_opt.py)
// Readback word: {8'hC5, payload[23:0]} selected by rd_addr_i.
// ==============================================================================
module calib_regs #(
    parameter int INIT_CTRL       = 0,
    parameter int INIT_OFF_L      = 0,   // Q8.8 LSB16
    parameter int INIT_OFF_R      = 0,
    parameter int INIT_GLITCH_L   = 0,   // Q8.8 LSB16
    parameter int INIT_GLITCH_R   = 0,
    parameter int INIT_XFADE_LOG2 = 0,
    parameter int INIT_DC_SHIFT   = 12,
    parameter int INIT_NS2        = 1,
    // HIL builds tie these to 0 at elaboration so Yosys keeps the associated
    // coefficients constant and removes their multipliers (runtime-writable
    // gain / 1st-order ns_coeff would overflow the LFE5U-25F's 28 MULT18X18D).
    // ns_coeff is unused in the default ns2 mode; all other registers, incl.
    // dither_scale in addr 9, remain writable.
    parameter bit SUPPORT_GAIN_WR     = 1,
    parameter bit SUPPORT_NS_COEFF_WR = 1
) (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        we_i,
    input  logic [3:0]  addr_i,
    input  logic [23:0] data_i,
    input  logic [3:0]  rd_addr_i,
    // rdata_o bits [31:24] are the constant 8'hC5 readback magic; toggle
    // coverage on the port is excluded (the payload bits are still gated
    // via rd_payload below).
    /* verilator coverage_off */
    output logic [31:0] rdata_o,
    /* verilator coverage_on */

    output logic        comp_en_o,
    output logic        glitch_en_o,
    output logic        xfade_en_o,
    output logic        dc_en_o,
    output logic signed [15:0] off_l_o,
    output logic signed [15:0] off_r_o,
    output logic signed [15:0] gain_pos_l_o,
    output logic signed [15:0] gain_neg_l_o,
    output logic signed [15:0] gain_pos_r_o,
    output logic signed [15:0] gain_neg_r_o,
    output logic signed [15:0] glitch_l_o,
    output logic signed [15:0] glitch_r_o,
    output logic [8:0]  dither_scale_o,
    output logic [8:0]  ns_coeff_o,
    output logic [2:0]  xfade_log2_o,
    output logic [4:0]  dc_shift_o,
    output logic        ns2_en_o
);

    logic [3:0]          ctrl_r;
    logic signed [15:0]  off_l_r, off_r_r;
    logic signed [15:0]  gain_pos_l_r, gain_neg_l_r;
    logic signed [15:0]  gain_pos_r_r, gain_neg_r_r;
    logic signed [15:0]  glitch_l_r, glitch_r_r;
    logic [8:0]          dither_scale_r, ns_coeff_r;
    logic [2:0]          xfade_log2_r;
    logic [4:0]          dc_shift_r;
    logic                ns2_en_r;

    always_ff @(posedge clk_i or posedge rst_i) begin
        if (rst_i) begin
            ctrl_r         <= INIT_CTRL[3:0];
            off_l_r        <= INIT_OFF_L[15:0];
            off_r_r        <= INIT_OFF_R[15:0];
            gain_pos_l_r   <= '0;
            gain_neg_l_r   <= '0;
            gain_pos_r_r   <= '0;
            gain_neg_r_r   <= '0;
            glitch_l_r     <= INIT_GLITCH_L[15:0];
            glitch_r_r     <= INIT_GLITCH_R[15:0];
            dither_scale_r <= 9'd256;
            ns_coeff_r     <= 9'd256;
            xfade_log2_r   <= INIT_XFADE_LOG2[2:0];
            dc_shift_r     <= INIT_DC_SHIFT[4:0];
            ns2_en_r       <= INIT_NS2[0];
        end else if (we_i) begin
            case (addr_i)
                4'd0:  ctrl_r         <= data_i[3:0];
                4'd1:  off_l_r        <= data_i[15:0];
                4'd2:  off_r_r        <= data_i[15:0];
                4'd3:  if (SUPPORT_GAIN_WR) gain_pos_l_r <= data_i[15:0];
                4'd4:  if (SUPPORT_GAIN_WR) gain_neg_l_r <= data_i[15:0];
                4'd5:  if (SUPPORT_GAIN_WR) gain_pos_r_r <= data_i[15:0];
                4'd6:  if (SUPPORT_GAIN_WR) gain_neg_r_r <= data_i[15:0];
                4'd7:  glitch_l_r     <= data_i[15:0];
                4'd8:  glitch_r_r     <= data_i[15:0];
                4'd9:  begin
                    dither_scale_r <= data_i[8:0];
                    if (SUPPORT_NS_COEFF_WR) ns_coeff_r <= data_i[17:9];
                end
                4'd10: xfade_log2_r   <= data_i[2:0];
                4'd11: dc_shift_r     <= data_i[4:0];
                4'd12: ns2_en_r       <= data_i[0];
                default: ;
            endcase
        end
    end

    assign comp_en_o      = ctrl_r[0];
    assign glitch_en_o    = ctrl_r[1];
    assign xfade_en_o     = ctrl_r[2];
    assign dc_en_o        = ctrl_r[3];
    assign off_l_o        = off_l_r;
    assign off_r_o        = off_r_r;
    assign gain_pos_l_o   = gain_pos_l_r;
    assign gain_neg_l_o   = gain_neg_l_r;
    assign gain_pos_r_o   = gain_pos_r_r;
    assign gain_neg_r_o   = gain_neg_r_r;
    assign glitch_l_o     = glitch_l_r;
    assign glitch_r_o     = glitch_r_r;
    assign dither_scale_o = dither_scale_r;
    assign ns_coeff_o     = ns_coeff_r;
    assign xfade_log2_o   = xfade_log2_r;
    assign dc_shift_o     = dc_shift_r;
    assign ns2_en_o       = ns2_en_r;

    logic [23:0] rd_payload;
    always @* begin
        case (rd_addr_i)
            4'd0:  rd_payload = {20'd0, ctrl_r};
            4'd1:  rd_payload = {{8{off_l_r[15]}}, off_l_r};
            4'd2:  rd_payload = {{8{off_r_r[15]}}, off_r_r};
            4'd3:  rd_payload = {{8{gain_pos_l_r[15]}}, gain_pos_l_r};
            4'd4:  rd_payload = {{8{gain_neg_l_r[15]}}, gain_neg_l_r};
            4'd5:  rd_payload = {{8{gain_pos_r_r[15]}}, gain_pos_r_r};
            4'd6:  rd_payload = {{8{gain_neg_r_r[15]}}, gain_neg_r_r};
            4'd7:  rd_payload = {{8{glitch_l_r[15]}}, glitch_l_r};
            4'd8:  rd_payload = {{8{glitch_r_r[15]}}, glitch_r_r};
            4'd9:  rd_payload = {6'd0, ns_coeff_r, dither_scale_r};
            4'd10: rd_payload = {21'd0, xfade_log2_r};
            4'd11: rd_payload = {19'd0, dc_shift_r};
            4'd12: rd_payload = {23'd0, ns2_en_r};
            default: rd_payload = 24'd0;
        endcase
    end
    assign rdata_o = {8'hC5, rd_payload};

endmodule
