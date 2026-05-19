// ==============================================================================
// 31-Tap Polyphase FIR Oversampler (2x) with Inverse Sinc Compensation
// SystemVerilog — Yosys-compatible subset
// Coefficients: scaled by 2^23. DC Gain = 2^24 (for 2x zero-insertion)
// ==============================================================================
module oversampler_fir #(
    parameter int WIDTH = 24
) (
    input  logic            clk_i,
    input  logic            rst_i,
    input  logic            clk_en_i,
    input  logic            frame_done_i,
    input  logic [5:0]      bit_cnt_i,

    input  logic [WIDTH-1:0] left_data_i,
    input  logic [WIDTH-1:0] right_data_i,

    output logic [WIDTH-1:0] left_data_o = 0,
    output logic [WIDTH-1:0] right_data_o = 0
);

    localparam int HISTORY_DEPTH = 16;
    localparam [4:0] PHASE0_TAPS = 5'd16;
    localparam [4:0] PHASE1_TAPS = 5'd15;
    localparam [5:0] MID_FRAME_BIT = 6'd32;
    localparam [1:0] PHASE_IDLE = 2'd0;
    localparam [1:0] PHASE0 = 2'd1;
    localparam [1:0] PHASE1 = 2'd2;

    // --------------------------------------------------------------------------
    // Coefficient ROM (case-based, no negative literals — use subtraction)
    // Phase 0 = Even taps (indices 0,2,...30) — 16 entries
    // Phase 1 = Odd taps  (indices 1,3,...29) — 15 entries
    // --------------------------------------------------------------------------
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
    // Saturation truncation helper (no local variables — Yosys limitation)
    // Arithmetic right-shift by 23, clip to [WIDTH-1:0]
    // --------------------------------------------------------------------------
    function automatic logic [WIDTH-1:0] sat_trunc;
        input logic signed [55:0] val;
        if      ($signed(val[55:23]) > 33'sd8388607)  sat_trunc = 24'd8388607;
        else if ($signed(val[55:23]) < -33'sd8388608) sat_trunc = -24'd8388608;
        else                                          sat_trunc = val[WIDTH+22:23];
    endfunction

    // --------------------------------------------------------------------------
    // History Buffer (16 samples deep)
    // --------------------------------------------------------------------------
    logic signed [WIDTH-1:0] history_l [0:HISTORY_DEPTH-1];
    logic signed [WIDTH-1:0] history_r [0:HISTORY_DEPTH-1];

    initial begin
        int i;
        for (i = 0; i < HISTORY_DEPTH; i = i + 1) begin
            history_l[i] = 0;
            history_r[i] = 0;
        end
    end

    // --------------------------------------------------------------------------
    // MAC State Machine
    // --------------------------------------------------------------------------
    logic [4:0]  mac_step = 0;
    logic [1:0]  phase = PHASE_IDLE;

    logic signed [55:0] accum_l = 0, accum_r = 0;
    logic [WIDTH-1:0]   phase0_l = 0, phase0_r = 0;
    logic [WIDTH-1:0]   phase1_l = 0, phase1_r = 0;

    integer j; // For reset loop — Yosys needs classic integer for generate

    always_ff @(posedge clk_i or posedge rst_i) begin
        if (rst_i) begin
            mac_step    <= '0;
            phase       <= '0;
            left_data_o <= '0;
            right_data_o<= '0;
            accum_l     <= '0;
            accum_r     <= '0;
            phase0_l    <= '0; phase0_r <= '0;
            phase1_l    <= '0; phase1_r <= '0;
            for (j=0; j<HISTORY_DEPTH; j=j+1) begin
                history_l[j] <= '0;
                history_r[j] <= '0;
            end
        end else if (clk_en_i) begin

            // ------------------------------------------------------------------
            // Output Latch (1 cycle before transmitter reads)
            // ------------------------------------------------------------------
            if (bit_cnt_i == 6'd0) begin
                left_data_o  <= phase1_l;
                right_data_o <= phase1_r;
            end else if (bit_cnt_i == MID_FRAME_BIT) begin
                left_data_o  <= phase0_l;
                right_data_o <= phase0_r;
            end

            // ------------------------------------------------------------------
            // Frame arrival: shift history, trigger Phase 0 MAC
            // ------------------------------------------------------------------
            if (frame_done_i) begin
                for (int i = HISTORY_DEPTH-1; i > 0; i--) begin
                    history_l[i] <= history_l[i-1];
                    history_r[i] <= history_r[i-1];
                end
                history_l[0] <= signed'(left_data_i);
                history_r[0] <= signed'(right_data_i);

                phase    <= PHASE0;
                mac_step <= '0;
                accum_l  <= '0;
                accum_r  <= '0;
            end

            // Mid-frame: trigger Phase 1 MAC
            if (bit_cnt_i == MID_FRAME_BIT && phase == PHASE_IDLE) begin
                phase    <= PHASE1;
                mac_step <= '0;
                accum_l  <= '0;
                accum_r  <= '0;
            end

            // ------------------------------------------------------------------
            // Sequential MAC (one multiply-add per cycle)
            // ------------------------------------------------------------------
            if (phase == PHASE0) begin
                if (mac_step < PHASE0_TAPS) begin
                    accum_l  <= accum_l + 56'($signed(history_l[mac_step[3:0]]) * $signed(coeff_p0(mac_step[3:0])));
                    accum_r  <= accum_r + 56'($signed(history_r[mac_step[3:0]]) * $signed(coeff_p0(mac_step[3:0])));
                    mac_step <= mac_step + 1'b1;
                end else begin
                    phase0_l <= sat_trunc(accum_l);
                    phase0_r <= sat_trunc(accum_r);
                    phase    <= PHASE_IDLE;
                end
            end else if (phase == PHASE1) begin
                if (mac_step < PHASE1_TAPS) begin
                    accum_l  <= accum_l + 56'($signed(history_l[mac_step[3:0]]) * $signed(coeff_p1(mac_step[3:0])));
                    accum_r  <= accum_r + 56'($signed(history_r[mac_step[3:0]]) * $signed(coeff_p1(mac_step[3:0])));
                    mac_step <= mac_step + 1'b1;
                end else begin
                    phase1_l <= sat_trunc(accum_l);
                    phase1_r <= sat_trunc(accum_r);
                    phase    <= PHASE_IDLE;
                end
            end

        end
    end

endmodule
