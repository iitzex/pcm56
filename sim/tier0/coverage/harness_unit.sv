`timescale 1ns/1ps
// Supplemental unit harness (coverage only): slip_xfade + jitter_monitor
// corners existing TBs may not reach: saturation both rails, log2 clamp,
// log2=0/en=0 bypass, mid-fade restart, fade_len=2 end, reset mid-fade;
// jitter: decreasing fill, slip coincident with frame boundary, slip bit
// in next sample, mute/valid bits, mid-stream reset, period min/max both.
module harness_unit;
    logic clk = 0;
    always #10 clk = ~clk;

    // ---------------- slip_xfade ----------------
    logic rst = 1, upd = 0, slip = 0, en = 0;
    logic [2:0] log2len = 0;
    logic [23:0] in_l = 0, in_r = 0;
    wire [23:0] out_l, out_r;
    slip_xfade xf (.clk_i(clk), .rst_i(rst), .update_i(upd), .slip_i(slip),
                   .en_i(en), .log2_len_i(log2len),
                   .left_data_i(in_l), .right_data_i(in_r),
                   .left_data_o(out_l), .right_data_o(out_r));
    task automatic push(input [23:0] l, input [23:0] r, input logic s);
        @(negedge clk); in_l = l; in_r = r; slip = s; upd = 1;
        @(negedge clk); upd = 0; slip = 0;
    endtask
    // idle cycles with update low (else-branch of always_ff)
    task automatic idle(input int n); repeat (n) @(negedge clk); endtask

    // ---------------- jitter_monitor ----------------
    logic jm_rst = 1, jm_bck = 0, jm_fd = 0, jm_slip = 0, jm_valid = 1, jm_mute = 0;
    logic [12:0] jm_fill = 13'd4000;
    wire jm_sv; wire [31:0] jm_sample, jm_slips, jm_frames;
    wire [15:0] jm_pmin, jm_pmax; wire [12:0] jm_fmin, jm_fmax;
    jitter_monitor jm (.mck_i(clk), .rst_i(jm_rst), .rx_frame_done_i(jm_fd),
        .bck_i(jm_bck), .fifo_fill_i(jm_fill), .slip_i(jm_slip),
        .fifo_valid_i(jm_valid), .mute_i(jm_mute), .sample_valid_o(jm_sv),
        .sample_o(jm_sample), .period_min_o(jm_pmin), .period_max_o(jm_pmax),
        .fill_min_o(jm_fmin), .fill_max_o(jm_fmax),
        .slip_count_o(jm_slips), .frame_count_o(jm_frames));
    always #40 jm_bck = ~jm_bck;
    task automatic jm_frame(input int mck_cycles, input logic slip_with);
        repeat (mck_cycles) @(posedge clk);
        @(posedge jm_bck); jm_fd = 1;
        if (slip_with) begin @(negedge clk); jm_slip = 1; @(negedge clk); jm_slip = 0; end
        @(posedge jm_bck); jm_fd = 0;
    endtask

    int i;
    initial begin
        // ---- slip_xfade ----
        repeat (4) @(negedge clk); rst = 0; idle(3);
        // bypass: en=0, log2=0; build huge positive slope near +FS
        en = 0; log2len = 0;
        push(24'h000000, 24'h000000, 0);
        push(24'h400000, -24'sd4194304, 0);      // slope +4M / -4M
        push(24'h7FFFFF, 24'h800000, 0);          // last at rails, slope ~+4M/-4M
        // enable log2=7 (clamp to 4), slip to opposite rail: blend saturates
        en = 1; log2len = 7;
        push(24'h800000, 24'h7FFFFF, 1);          // sat + (L), sat - (R)
        for (i = 0; i < 20; i++) push(24'h800000 + i*1000, 24'h7FFFFF - i*1000, 0);
        // mid-fade restart: log2=4, ramp, slip, 3 steps, slip again
        log2len = 4;
        for (i = 0; i < 6; i++) push(i*2000, -i*2000, 0);
        push(24'sd100000, -24'sd100000, 1);
        for (i = 0; i < 3; i++) push(24'sd102000 + i*2000, -24'sd102000 - i*2000, 0);
        push(-24'sd50000, 24'sd50000, 1);         // restart during fade
        for (i = 0; i < 20; i++) push(-24'sd48000 + i*2000, 24'sd48000 - i*2000, 0);
        // shortest fade log2=1 (len 2): k=1 slip, k=2 end
        log2len = 1;
        for (i = 0; i < 4; i++) push(i*3000, i*3000, 0);
        push(24'sd50000, 24'sd50000, 1);
        push(24'sd53000, 24'sd53000, 0);
        push(24'sd56000, 24'sd56000, 0);
        // en=1 but log2=0 (inactive), slip ignored; en=0 log2=4 slip ignored
        log2len = 0; push(24'sd12345, -24'sd12345, 1); push(24'sd23456, -24'sd23456, 0);
        en = 0; log2len = 4; push(24'sd34567, -24'sd34567, 1); push(24'sd45678, -24'sd45678, 0);
        // reset mid-fade
        en = 1; log2len = 4;
        push(24'sd99999, -24'sd99999, 1); push(24'sd100000, -24'sd100000, 0);
        @(negedge clk); rst = 1; repeat (3) @(negedge clk); rst = 0;
        push(24'sd1111, -24'sd1111, 0); idle(4);
        $display("[HARNESS-UNIT] xfade out=%0d %0d", $signed(out_l), $signed(out_r));

        // ---- jitter_monitor ----
        repeat (6) @(posedge clk); jm_rst = 0;
        jm_frame(10, 0);                    // reference
        jm_fill = 13'd3000; jm_frame(200, 0);   // fill_min update, period set
        jm_fill = 13'd3500; jm_frame(300, 0);   // period_max, fill between
        jm_fill = 13'd2500; jm_mute = 1; jm_valid = 0;
        jm_frame(150, 0);                   // period_min, fill_min again, mute/valid bits
        // slip between frames -> slip bit in next sample
        @(negedge clk); jm_slip = 1; @(negedge clk); jm_slip = 0;
        jm_fill = 13'd2600; jm_mute = 0; jm_valid = 1; jm_frame(256, 0);
        // slip coincident-ish with frame boundary (pending override path)
        jm_fill = 13'd2700; jm_frame(256, 1);
        jm_fill = 13'd2800; jm_frame(256, 0);
        // no frames for a while (cycle_cnt increments), then reset mid-stream
        repeat (100) @(posedge clk);
        @(negedge clk); jm_rst = 1; repeat (4) @(posedge clk); jm_rst = 0;
        jm_fill = 13'd100; jm_frame(10, 0);
        jm_fill = 13'd200; jm_frame(256, 0);
        repeat (30) @(posedge clk);
        $display("[HARNESS-UNIT] jitter frames=%0d slips=%0d pmin=%0d pmax=%0d fmin=%0d fmax=%0d",
                 jm_frames, jm_slips, jm_pmin, jm_pmax, jm_fmin, jm_fmax);
        $finish;
    end
    initial begin #20000000; $fatal(1, "harness_unit timeout"); end
endmodule
