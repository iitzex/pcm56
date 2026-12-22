`timescale 1ns/1ps
// ==============================================================================
// FIFO Slip Crossfade Concealment (software-only, default bypassed)
//
// When the async FIFO repeats or drops a frame (source clock drift), the
// output waveform takes a one-sample phase jump. Instead of passing the
// discontinuity straight through, blend from a linear extrapolation of the
// pre-slip trajectory to the new stream over 2^log2_len input frames:
//
//   old_k = last_out + slope * k          (slope = last_out - prev_out)
//   out_k = old_k + ((in_k - old_k) * k) >> log2_len,   k = 1 .. 2^log2_len
//
// At k = length the output equals the input exactly, so the fade always
// lands back on the true stream. Runs at the input frame rate, before the
// oversampling FIR, which further smooths the residual. A new slip during
// an active fade restarts the fade from the current output/slope.
//
// Output is registered at update_i (one frame of latency): the blend
// multipliers are then off the FIFO->FIR/DSP combinational path, which
// failed MCK timing when the fade was enabled by default (Tier 0
// synth eval, 2026-12-22). Bypass values are bit-identical to input,
// just delayed by the same one frame as the faded path.
// State (prev/last/slope) tracks even while bypassed so enabling
// mid-stream starts from a valid trajectory.
// ==============================================================================
module slip_xfade (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        update_i,     // one pulse per input frame
    input  logic        slip_i,       // pulse with update_i: this frame jumped
    input  logic        en_i,
    input  logic [2:0]  log2_len_i,   // 0=off, 4=16 frames, 7=128 frames
    input  logic [23:0] left_data_i,
    input  logic [23:0] right_data_i,
    output logic [23:0] left_data_o,
    output logic [23:0] right_data_o
);

    logic signed [24:0] last_l = '0, last_r = '0;   // last output sample
    logic signed [24:0] slope_l = '0, slope_r = '0; // last - prev output
    logic signed [24:0] anchor_l = '0, anchor_r = '0; // frozen at fade start
    logic signed [24:0] fslope_l = '0, fslope_r = '0;
    logic [7:0]         fade_k = 8'd0;              // 0 = not fading
    logic               fading = 1'b0;

    // Length clamped to 16 frames: model shows longer linear
    // extrapolation diverges on sine content (click metric worse
    // than no fade at 32/64 frames, 1 kHz).
    wire [2:0] log2_clamped = (log2_len_i > 3'd4) ? 3'd4 : log2_len_i;
    wire active = en_i && (log2_clamped != 3'd0);
    wire [7:0] fade_len = 8'd1 << log2_clamped;

    // Extrapolated old trajectory at step k (k = fade_k+1 for this frame).
    wire [4:0] k_next = slip_i ? 5'd1 : (fade_k[4:0] + 5'd1);
    // On the slip frame itself the anchor is the live last/slope (k=1);
    // afterwards use the values frozen at fade start so the extrapolated
    // trajectory does not compound with the blended output.
    wire signed [24:0] base_l = slip_i ? last_l : anchor_l;
    wire signed [24:0] base_r = slip_i ? last_r : anchor_r;
    wire signed [24:0] bslope_l = slip_i ? slope_l : fslope_l;
    wire signed [24:0] bslope_r = slip_i ? slope_r : fslope_r;
    // Widths sized to actual ranges (slope 25b, k<=16): old 30b,
    // diff 31b, blend 36b. Wider datapaths cost MULT18s OS4 cannot spare.
    wire signed [29:0] old_l = $signed({{5{base_l[24]}}, base_l}) +
                               $signed(bslope_l) * $signed({1'b0, k_next});
    wire signed [29:0] old_r = $signed({{5{base_r[24]}}, base_r}) +
                               $signed(bslope_r) * $signed({1'b0, k_next});
    wire signed [29:0] in_l = $signed({{6{left_data_i[23]}}, left_data_i});
    wire signed [29:0] in_r = $signed({{6{right_data_i[23]}}, right_data_i});

    wire signed [35:0] blend_l = $signed({{6{old_l[29]}}, old_l}) +
        ((($signed(in_l - old_l)) * $signed({1'b0, k_next})) >>> log2_clamped);
    wire signed [35:0] blend_r = $signed({{6{old_r[29]}}, old_r}) +
        ((($signed(in_r - old_r)) * $signed({1'b0, k_next})) >>> log2_clamped);

    function automatic logic [23:0] sat24(input logic signed [35:0] v);
        if (v > 36'sd8388607)
            sat24 = 24'h7FFFFF;
        else if (v < -36'sd8388608)
            sat24 = 24'h800000;
        else
            sat24 = v[23:0];
    endfunction

    wire do_fade = active && (fading || slip_i);
    wire [23:0] faded_l = sat24(blend_l);
    wire [23:0] faded_r = sat24(blend_r);

    wire [23:0] out_l = do_fade ? faded_l : left_data_i;
    wire [23:0] out_r = do_fade ? faded_r : right_data_i;
    logic [23:0] out_l_r = '0, out_r_r = '0;
    assign left_data_o  = out_l_r;
    assign right_data_o = out_r_r;

    always_ff @(posedge clk_i or posedge rst_i) begin
        if (rst_i) begin
            last_l  <= '0;
            last_r  <= '0;
            slope_l <= '0;
            slope_r <= '0;
            anchor_l <= '0;
            anchor_r <= '0;
            fslope_l <= '0;
            fslope_r <= '0;
            fade_k  <= 8'd0;
            fading  <= 1'b0;
            out_l_r <= '0;
            out_r_r <= '0;
        end else if (update_i) begin
            out_l_r <= out_l;
            out_r_r <= out_r;
            slope_l <= $signed({out_l[23], out_l}) - last_l;
            slope_r <= $signed({out_r[23], out_r}) - last_r;
            last_l  <= $signed({out_l[23], out_l});
            last_r  <= $signed({out_r[23], out_r});
            if (active && slip_i) begin
                // (Re)start fade; this frame was k=1. Freeze anchor/slope
                // (pre-slip trajectory) for the remaining steps.
                anchor_l <= last_l;
                anchor_r <= last_r;
                fslope_l <= slope_l;
                fslope_r <= slope_r;
                fading <= (fade_len > 8'd1);
                fade_k <= 8'd1;
            end else if (fading) begin
                if (k_next >= fade_len) begin
                    fading <= 1'b0;
                    fade_k <= 8'd0;
                end else begin
                    fade_k <= k_next;
                end
            end
        end
    end

endmodule
