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
// Two-cycle pipeline (OS4 resource/timing work, 2026-12-22): update_i fires
// once per input frame (>= 64 BCK apart in every supported configuration),
// so the blend is split across two MCK cycles instead of one cascaded
// multiplier chain that limited MCK Fmax (~29.9 MHz placed, critical path):
//   stage A (update_i):   running-trajectory add + diff, operand latch
//   stage B (update_i+1): shift-add product, shift, add, sat, state update
// Output is therefore registered one MCK after update_i (was: at update_i).
// All consumers sample the output a full frame later (FIR frame_trigger of
// the next frame, NOS dsp_update), so the extra cycle is invisible to the
// datapath. Direct-output test harnesses sample one cycle later.
//
// Multiplier removal (8 MULT18X18D -> 0, OS4 DSP budget):
//   - old_k = base + bslope*k is a running accumulator instead of a
//     25x6 multiply: repeated addition is exact for the frozen
//     anchor/fslope, so old_k is bit-identical whenever it is consumed
//     (do_fade frames). State is maintained even while bypassed, matching
//     the fade_k rewind quirk below.
//   - (in-old)*k with unsigned k <= 16 is an exact 5-term shift-add
//     (35-bit), then the same arithmetic >>> log2 as before: floor shift
//     of the exact product, bit-identical to the former 36-bit multiply.
//
// Bypass values are bit-identical to input, just delayed by the same
// two MCK as the faded path. State (prev/last/slope) tracks even while
// bypassed so enabling mid-stream starts from a valid trajectory.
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

    // Length clamped to 16 frames: model shows longer linear
    // extrapolation diverges on sine content (click metric worse
    // than no fade at 32/64 frames, 1 kHz).
    wire [2:0] log2_clamped = (log2_len_i > 3'd4) ? 3'd4 : log2_len_i;
    wire active = en_i && (log2_clamped != 3'd0);
    /* verilator coverage_off */
    wire [4:0] fade_len = 5'd1 << log2_clamped;
    /* verilator coverage_on */

    // fade_k <= 15 in the register (advance only when k_next < fade_len
    // <= 16), so k_next <= 16 always fits 5 bits. Bits 4+ of fade_k and
    // 5+ of fade_len are structural zeros (k <= 16 clamping); toggle
    // coverage excludes the declarations (same convention as the LFSR /
    // quantization-grid exclusions in audio_dsp.sv).
    /* verilator coverage_off */
    logic [4:0] fade_k = 5'd0;              // 0 = not fading
    /* verilator coverage_on */
    logic       fading = 1'b0;

    wire [4:0] k_next = slip_i ? 5'd1 : (fade_k + 5'd1);
    wire do_fade = active && (fading || slip_i);

    // --------------------------------------------------------------------------
    // Stage A (update_i): running extrapolation + operand latch.
    // old_next equals base + bslope*k_next for the k this frame blends
    // with, formed without a multiplier:
    //   active slip (re)start: pre-slip last+slope (k=1; anchor/fslope are
    //     re-frozen to these values, so anchor+fslope*1 == last+slope)
    //   slip while bypassed mid-fade: old anchor+fslope (k rewinds to 1,
    //     anchor/fslope NOT refrozen -- mirrored quirk of the fade_k
    //     state machine advancing while bypassed)
    //   otherwise fading: old + fslope (k advances by one; exact)
    //   idle: hold (value unused; do_fade requires fading or slip)
    // Only the do_fade cases are consumed, and there old_next is
    // bit-identical to the former base + bslope*k product.
    // --------------------------------------------------------------------------
    logic signed [24:0] last_l = '0, last_r = '0;     // last output sample
    logic signed [24:0] slope_l = '0, slope_r = '0;   // last - prev output
    logic signed [24:0] anchor_l = '0, anchor_r = '0; // frozen at fade start
    logic signed [24:0] fslope_l = '0, fslope_r = '0;
    logic signed [29:0] old_l = '0, old_r = '0;       // anchor + fslope*fade_k

    wire signed [29:0] old_restart_l = $signed({{5{last_l[24]}}, last_l}) + slope_l;
    wire signed [29:0] old_restart_r = $signed({{5{last_r[24]}}, last_r}) + slope_r;
    wire signed [29:0] old_rewind_l  = $signed({{5{anchor_l[24]}}, anchor_l}) + fslope_l;
    wire signed [29:0] old_rewind_r  = $signed({{5{anchor_r[24]}}, anchor_r}) + fslope_r;
    wire signed [29:0] old_step_l    = old_l + fslope_l;
    wire signed [29:0] old_step_r    = old_r + fslope_r;

    wire signed [29:0] old_next_l =
        (active && slip_i)        ? old_restart_l :
        (!active && slip_i && fading) ? old_rewind_l :
        fading                    ? old_step_l    : old_l;
    wire signed [29:0] old_next_r =
        (active && slip_i)        ? old_restart_r :
        (!active && slip_i && fading) ? old_rewind_r :
        fading                    ? old_step_r    : old_r;

    wire signed [29:0] in30_l = $signed({{6{left_data_i[23]}}, left_data_i});
    wire signed [29:0] in30_r = $signed({{6{right_data_i[23]}}, right_data_i});
    // |in - old| < 2^29: 30-bit, no wrap (same range as the former
    // 36-bit-context subtraction).
    wire signed [29:0] diff_l = in30_l - old_next_l;
    wire signed [29:0] diff_r = in30_r - old_next_r;

    logic               upd_q = 1'b0;
    logic signed [29:0] old_q_l = '0, old_q_r = '0;
    logic signed [29:0] diff_q_l = '0, diff_q_r = '0;
    logic [23:0]        in_q_l = '0, in_q_r = '0;
    logic [4:0]         k_q = 5'd0;
    logic [4:0]         len_q = 5'd1;
    logic [2:0]         s_q = 3'd0;
    logic               fade_q = 1'b0;     // do_fade of the latched frame
    logic               restart_q = 1'b0;  // active && slip of the latched frame

    always_ff @(posedge clk_i or posedge rst_i) begin
        if (rst_i) begin
            upd_q     <= 1'b0;
            old_q_l   <= '0; old_q_r   <= '0;
            diff_q_l  <= '0; diff_q_r  <= '0;
            in_q_l    <= '0; in_q_r    <= '0;
            k_q       <= 5'd0;
            len_q     <= 5'd1;
            s_q       <= 3'd0;
            fade_q    <= 1'b0;
            restart_q <= 1'b0;
        end else begin
            // update_i pulses are >= 64 BCK apart (one per input frame),
            // so stage B always consumes before stage A re-latches.
            upd_q <= update_i;
            if (update_i) begin
                old_q_l   <= old_next_l;
                old_q_r   <= old_next_r;
                diff_q_l  <= diff_l;
                diff_q_r  <= diff_r;
                in_q_l    <= left_data_i;
                in_q_r    <= right_data_i;
                k_q       <= k_next;
                len_q     <= fade_len;
                s_q       <= log2_clamped;
                fade_q    <= do_fade;
                restart_q <= active && slip_i;
            end
        end
    end

    // --------------------------------------------------------------------------
    // Stage B (update_i+1): exact diff*k by shift-add (k <= 16), the same
    // arithmetic >>> s of the exact product, + old, sat24. Replaces the
    // 30x6 MULT18 pair per channel and shortens the register-feeding path
    // to LUT adder levels only.
    // --------------------------------------------------------------------------
    function automatic logic signed [34:0] mul_k(
        input logic signed [29:0] x,
        input logic [4:0]         k);
        logic signed [34:0] xs, acc;
        begin
            xs = $signed({{5{x[29]}}, x});
            acc = 35'sd0;
            for (int i = 0; i < 5; i++)
                if (k[i]) acc = acc + (xs <<< i);
            mul_k = acc;
        end
    endfunction

    wire signed [34:0] prod_l = mul_k(diff_q_l, k_q);
    wire signed [34:0] prod_r = mul_k(diff_q_r, k_q);
    // |blend| < 2^30: 36-bit like the former expression, sat24 clips.
    wire signed [35:0] blend_l = $signed({{1{old_q_l[29]}}, old_q_l})
                               + (prod_l >>> s_q);
    wire signed [35:0] blend_r = $signed({{1{old_q_r[29]}}, old_q_r})
                               + (prod_r >>> s_q);

    function automatic logic [23:0] sat24(input logic signed [35:0] v);
        if (v > 36'sd8388607)
            sat24 = 24'h7FFFFF;
        else if (v < -36'sd8388608)
            sat24 = 24'h800000;
        else
            sat24 = v[23:0];
    endfunction

    wire [23:0] faded_l = sat24(blend_l);
    wire [23:0] faded_r = sat24(blend_r);

    wire [23:0] out_l = fade_q ? faded_l : in_q_l;
    wire [23:0] out_r = fade_q ? faded_r : in_q_r;
    logic [23:0] out_l_r = '0, out_r_r = '0;
    assign left_data_o  = out_l_r;
    assign right_data_o = out_r_r;

    // State update moves with the output to stage B; restart/advance
    // decisions use the latched frame controls, pre-update last/slope
    // (nonblocking) and the fade state as of the update edge.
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
            old_l   <= '0;
            old_r   <= '0;
            fade_k  <= 5'd0;
            fading  <= 1'b0;
            out_l_r <= '0;
            out_r_r <= '0;
        end else if (upd_q) begin
            out_l_r <= out_l;
            out_r_r <= out_r;
            slope_l <= $signed({out_l[23], out_l}) - last_l;
            slope_r <= $signed({out_r[23], out_r}) - last_r;
            last_l  <= $signed({out_l[23], out_l});
            last_r  <= $signed({out_r[23], out_r});
            if (restart_q) begin
                // (Re)start fade; this frame was k=1. Freeze anchor/slope
                // (pre-slip trajectory) for the remaining steps.
                anchor_l <= last_l;
                anchor_r <= last_r;
                fslope_l <= slope_l;
                fslope_r <= slope_r;
                fading <= (len_q > 5'd1);
                fade_k <= 5'd1;
            end else if (fading) begin
                if (k_q >= len_q) begin
                    fading <= 1'b0;
                    fade_k <= 5'd0;
                end else begin
                    fade_k <= k_q;
                end
            end
            // Running accumulator mirrors the anchor/fslope*fade_k state;
            // old_next (stage A) already implemented the restart/rewind/
            // advance case analysis, so latch it through unchanged.
            old_l <= old_q_l;
            old_r <= old_q_r;
        end
    end

endmodule
