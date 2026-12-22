`timescale 1ns/1ps
// ==============================================================================
// Input jitter / drift monitor (MCK domain)
//
// Measures the source frame period in MCK cycles (toggle-synced from the
// receiver frame_done) and tracks FIFO fill extremes. One sample is emitted
// per input frame for ILA capture (CAPTURE_SRC=3 in pcm56_ila_top):
//   sample_o = {period_cycles[15:0], fill[12:0], mute, valid, slip}
// slip_count_o totals repeat/drop slips since reset (fill min/max are
// tracked over the same window); slip bit marks the frame after a slip.
// Host analysis (analyze_jitter.py) derives rate offset in ppm from the
// mean period vs nominal (MCK_PER_BCK*64) and period jitter from the
// distribution; fill trend shows buffer margin consumption.
// Period edges are BCK-quantized (frame_done is a BCK-domain pulse),
// so single-frame resolution is one BCK cycle; the mean over many frames
// still resolves ppm-level rate offset. This measures drift/wander and coarse
// period jitter, not oscillator phase noise (see docs/jitter.md).
// ==============================================================================
module jitter_monitor (
    input  logic        mck_i,
    input  logic        rst_i,
    input  logic        rx_frame_done_i,  // BCK-domain pulse
    input  logic        bck_i,
    input  logic [12:0] fifo_fill_i,
    input  logic        slip_i,        // MCK-domain pulse per repeat/drop slip
    input  logic        fifo_valid_i,
    input  logic        mute_i,

    output logic        sample_valid_o,
    output logic [31:0] sample_o,
    output logic [15:0] period_min_o,
    output logic [15:0] period_max_o,
    output logic [12:0] fill_min_o,
    output logic [12:0] fill_max_o,
    output logic [31:0] slip_count_o,
    output logic [31:0] frame_count_o
);

    // Toggle in BCK domain, synchronize to MCK (same scheme as watchdog).
    logic frame_toggle = 1'b0;
    always_ff @(posedge bck_i or posedge rst_i) begin
        if (rst_i) frame_toggle <= 1'b0;
        else if (rx_frame_done_i) frame_toggle <= ~frame_toggle;
    end

    logic [2:0]  sync = 3'd0;
    logic [15:0] cycle_cnt = 16'd0;
    logic        have_first = 1'b0;
    logic        slip_pending = 1'b0;

    always_ff @(posedge mck_i or posedge rst_i) begin
        if (rst_i) begin
            sync          <= 3'd0;
            cycle_cnt     <= 16'd0;
            have_first    <= 1'b0;
            sample_valid_o <= 1'b0;
            sample_o      <= 32'd0;
            period_min_o  <= 16'hFFFF;
            period_max_o  <= 16'd0;
            fill_min_o    <= 13'h1FFF;
            fill_max_o    <= 13'd0;
            slip_count_o  <= 32'd0;
            frame_count_o <= 32'd0;
        end else begin
            sync <= {sync[1:0], frame_toggle};
            if (slip_i) begin
                slip_count_o <= slip_count_o + 32'd1;
                slip_pending <= 1'b1;
            end
            sample_valid_o <= 1'b0;
            if (sync[2] != sync[1]) begin
                // Input frame boundary (delayed by synchronizer, constant).
                if (have_first) begin
                    sample_valid_o <= 1'b1;
                    sample_o <= {cycle_cnt, fifo_fill_i, mute_i,
                                 fifo_valid_i, slip_pending};
                    if (cycle_cnt < period_min_o) period_min_o <= cycle_cnt;
                    if (cycle_cnt > period_max_o) period_max_o <= cycle_cnt;
                    if (fifo_fill_i < fill_min_o) fill_min_o <= fifo_fill_i;
                    if (fifo_fill_i > fill_max_o) fill_max_o <= fifo_fill_i;
                    frame_count_o <= frame_count_o + 32'd1;
                end
                slip_pending <= slip_i;
                have_first <= 1'b1;
                cycle_cnt  <= 16'd1;
            end else begin
                cycle_cnt <= cycle_cnt + 16'd1;
            end
        end
    end

endmodule
