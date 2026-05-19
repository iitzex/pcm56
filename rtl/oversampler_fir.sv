// ==============================================================================
// 31-Tap Polyphase FIR Oversampler (2x) with Inverse Sinc Compensation
// SystemVerilog (IEEE 1800-2012) — Yosys-compatible subset.
//
// DSP Architecture & Theory:
// - Oversampling Factor: 2x interpolation via zero-insertion followed by FIR filtering.
// - Filter taps: 31-tap linear-phase symmetrical FIR.
// - Polyphase decomposition splits the 31-tap filter into two parallel phases:
//   - Phase 0 (Even taps): 16 coefficients (indices 0, 2, ..., 30).
//   - Phase 1 (Odd taps): 15 coefficients (indices 1, 3, ..., 29).
// - Coeff scaling: Fixed-point signed coefficients scaled by 2^23 (Q1.23 format).
// - Inverse Sinc (x/sin(x)) compensation is embedded in the coefficients to correct
//   the high-frequency aperture roll-off caused by the Zero-Order Hold (ZOH) DAC.
// ==============================================================================
module oversampler_fir #(
    parameter int WIDTH = 24
) (
    input  logic             clk_i,
    input  logic             rst_i,
    input  logic             clk_en_i,
    input  logic             frame_done_i,
    input  logic [5:0]       bit_cnt_i,

    input  logic [WIDTH-1:0] left_data_i,
    input  logic [WIDTH-1:0] right_data_i,

    output logic [WIDTH-1:0] left_data_o = '0,
    output logic [WIDTH-1:0] right_data_o = '0
);

    localparam int HISTORY_DEPTH = 16;
    localparam logic [4:0] PHASE0_TAPS = 5'd16;
    localparam logic [4:0] PHASE1_TAPS = 5'd15;
    localparam logic [5:0] MID_FRAME_BIT = 6'd32;
    localparam logic [1:0] PHASE_IDLE = 2'd0;
    localparam logic [1:0] PHASE0 = 2'd1;
    localparam logic [1:0] PHASE1 = 2'd2;

    // --------------------------------------------------------------------------
    // Coefficient ROM (Case-based, subtraction used for negative values for Yosys)
    // --------------------------------------------------------------------------
    // Phase 0: Even tap coefficients (scaled by 2^23)
    function automatic logic signed [24:0] coeff_p0;
        input logic [3:0] idx;
        case (idx)
            4'd0:  coeff_p0 = 25'sd0;
            4'd1:  coeff_p0 = 25'sd0 - 25'sd4;
            4'd2:  coeff_p0 = 25'sd235;
            4'd3:  coeff_p0 = 25'sd4727;
            4'd4:  coeff_p0 = 25'sd0 - 25'sd38262;
            4'd5:  coeff_p0 = 25'sd0 - 25'sd216837;
            4'd6:  coeff_p0 = 25'sd786042;
            4'd7:  coeff_p0 = 25'sd3658397;
            4'd8:  coeff_p0 = 25'sd3658397;
            4'd9:  coeff_p0 = 25'sd786042;
            4'd10: coeff_p0 = 25'sd0 - 25'sd216837;
            4'd11: coeff_p0 = 25'sd0 - 25'sd38262;
            4'd12: coeff_p0 = 25'sd4727;
            4'd13: coeff_p0 = 25'sd235;
            4'd14: coeff_p0 = 25'sd0 - 25'sd4;
            4'd15: coeff_p0 = 25'sd0;
            default: coeff_p0 = 25'sd0;
        endcase
    endfunction

    // Phase 1: Odd tap coefficients (scaled by 2^23)
    function automatic logic signed [24:0] coeff_p1;
        input logic [3:0] idx;
        case (idx)
            4'd0:  coeff_p1 = 25'sd0;
            4'd1:  coeff_p1 = 25'sd0 - 25'sd3;
            4'd2:  coeff_p1 = 25'sd1675;
            4'd3:  coeff_p1 = 25'sd812;
            4'd4:  coeff_p1 = 25'sd0 - 25'sd136077;
            4'd5:  coeff_p1 = 25'sd0 - 25'sd18176;
            4'd6:  coeff_p1 = 25'sd2204543;
            4'd7:  coeff_p1 = 25'sd4283072;
            4'd8:  coeff_p1 = 25'sd2204543;
            4'd9:  coeff_p1 = 25'sd0 - 25'sd18176;
            4'd10: coeff_p1 = 25'sd0 - 25'sd136077;
            4'd11: coeff_p1 = 25'sd812;
            4'd12: coeff_p1 = 25'sd1675;
            4'd13: coeff_p1 = 25'sd0 - 25'sd3;
            4'd14: coeff_p1 = 25'sd0;
            default: coeff_p1 = 25'sd0;
        endcase
    endfunction

    // --------------------------------------------------------------------------
    // Parametric Saturation and Truncation Helper
    // Arithmetic right-shift by 23, clip to signed boundaries of target WIDTH.
    // --------------------------------------------------------------------------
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

    // --------------------------------------------------------------------------
    // History Buffer (16 samples deep, signed registers)
    // --------------------------------------------------------------------------
    logic signed [WIDTH-1:0] history_l [0:HISTORY_DEPTH-1];
    logic signed [WIDTH-1:0] history_r [0:HISTORY_DEPTH-1];

    // --------------------------------------------------------------------------
    // MAC Sequential Execution State Machine
    // --------------------------------------------------------------------------
    logic [4:0]          mac_step = 5'd0;
    logic [1:0]          phase = PHASE_IDLE;

    logic signed [55:0]  accum_l = 56'd0, accum_r = 56'd0;
    logic [WIDTH-1:0]    phase0_l = '0, phase0_r = '0;
    logic [WIDTH-1:0]    phase1_l = '0, phase1_r = '0;

    always_ff @(posedge clk_i or posedge rst_i) begin
        if (rst_i) begin
            mac_step     <= 5'd0;
            phase        <= PHASE_IDLE;
            left_data_o  <= '0;
            right_data_o <= '0;
            accum_l      <= 56'd0;
            accum_r      <= 56'd0;
            phase0_l     <= '0; phase0_r <= '0;
            phase1_l     <= '0; phase1_r <= '0;
            for (int i = 0; i < HISTORY_DEPTH; i++) begin
                history_l[i] <= '0;
                history_r[i] <= '0;
            end
        end else if (clk_en_i) begin

            // ------------------------------------------------------------------
            // Output Latch (synchronized to serialization edges)
            // Phase 1 updates at bit_cnt == 0, Phase 0 updates at bit_cnt == 32
            // ------------------------------------------------------------------
            if (bit_cnt_i == 6'd0) begin
                left_data_o  <= phase1_l;
                right_data_o <= phase1_r;
            end else if (bit_cnt_i == MID_FRAME_BIT) begin
                left_data_o  <= phase0_l;
                right_data_o <= phase0_r;
            end

            // ------------------------------------------------------------------
            // Frame Arrival: shift sample history buffers, trigger Phase 0 MAC
            // ------------------------------------------------------------------
            if (frame_done_i) begin
                for (int i = HISTORY_DEPTH-1; i > 0; i--) begin
                    history_l[i] <= history_l[i-1];
                    history_r[i] <= history_r[i-1];
                end
                history_l[0] <= left_data_i;
                history_r[0] <= right_data_i;

                phase    <= PHASE0;
                mac_step <= 5'd0;
                accum_l  <= 56'd0;
                accum_r  <= 56'd0;
            end

            // Mid-Frame trigger: start Phase 1 MAC (odd taps calculation)
            if (bit_cnt_i == MID_FRAME_BIT && phase == PHASE_IDLE) begin
                phase    <= PHASE1;
                mac_step <= 5'd0;
                accum_l  <= 56'd0;
                accum_r  <= 56'd0;
            end

            // ------------------------------------------------------------------
            // Sequential Multiply-Accumulate (MAC) Execution Path
            // Calculates one tap product per master clock cycle
            // ------------------------------------------------------------------
            if (phase == PHASE0) begin
                if (mac_step < PHASE0_TAPS) begin
                    accum_l  <= accum_l + 56'($signed(history_l[mac_step[3:0]]) * $signed(coeff_p0(mac_step[3:0])));
                    accum_r  <= accum_r + 56'($signed(history_r[mac_step[3:0]]) * $signed(coeff_p0(mac_step[3:0])));
                    mac_step <= mac_step + 5'd1;
                end else begin
                    phase0_l <= sat_trunc(accum_l);
                    phase0_r <= sat_trunc(accum_r);
                    phase    <= PHASE_IDLE;
                end
            end else if (phase == PHASE1) begin
                if (mac_step < PHASE1_TAPS) begin
                    accum_l  <= accum_l + 56'($signed(history_l[mac_step[3:0]]) * $signed(coeff_p1(mac_step[3:0])));
                    accum_r  <= accum_r + 56'($signed(history_r[mac_step[3:0]]) * $signed(coeff_p1(mac_step[3:0])));
                    mac_step <= mac_step + 5'd1;
                end else begin
                    phase1_l <= sat_trunc(accum_l);
                    phase1_r <= sat_trunc(accum_r);
                    phase    <= PHASE_IDLE;
                end
            end

        end
    end

endmodule
