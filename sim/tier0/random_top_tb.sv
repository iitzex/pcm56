`timescale 1ns/1ps
// Tier-0 FIFO randomized top-level test (2026-12-22, Ho request).
// Config via `defines (runner: sim/tier0/run_rtl_random.py):
//   RT_FORMAT_I2S RT_OS_FACTOR RT_RX_WIDTH RT_SLOT_BITS RT_FIFO_AW
//   RT_PREFILL RT_XFADE_LOG2 RT_MCK_PER_BCK
// Plusargs: seed, frames, bck_half, bck_half2, switch_at (out frame),
//   pattern (0 seq,1 random,2 zero,3 fullscale-alt,4 seq+silence bursts),
//   silence_at, silence_len (input frames), clockloss_at, clockloss_len
//   (out frames), reset_at (out frame, -1 off), expect_recover (1 default)
// Checks: fill<=depth, no X on debug, seq monotone (pattern 0/4, outside
// silence/recenter windows seq may jump forward only), drop-slip spacing
// >=4 clean frames in centered mode, end-of-run recovery: primed, valid
// flowing, fill inside [lo_wm/2, gross] (centered) after nominal tail.
`ifndef RT_FORMAT_I2S
 `define RT_FORMAT_I2S 1
`endif
`ifndef RT_OS_FACTOR
 `define RT_OS_FACTOR 1
`endif
`ifndef RT_RX_WIDTH
 `define RT_RX_WIDTH 24
`endif
`ifndef RT_SLOT_BITS
 `define RT_SLOT_BITS 32
`endif
`ifndef RT_FIFO_AW
 `define RT_FIFO_AW 8
`endif
`ifndef RT_PREFILL
 `define RT_PREFILL -1
`endif
`ifndef RT_XFADE_LOG2
 `define RT_XFADE_LOG2 2
`endif
`ifndef RT_MCK_PER_BCK
 `define RT_MCK_PER_BCK 4
`endif
module random_top_tb;
    localparam int FORMAT_I2S = `RT_FORMAT_I2S;
    localparam int OS_FACTOR  = `RT_OS_FACTOR;
    localparam int RX_WIDTH   = `RT_RX_WIDTH;
    localparam int SLOT_BITS  = `RT_SLOT_BITS;
    localparam int FIFO_AW    = `RT_FIFO_AW;
    localparam int PREFILL    = `RT_PREFILL;
    localparam int DEPTH      = 1 << FIFO_AW;
    localparam int CENTER     = DEPTH / 2;
    localparam int PREFILL_EFF = (PREFILL < 0) ? CENTER : PREFILL;
    localparam bit CENTERED   = (PREFILL_EFF != 0);

    logic mck = 0, rst_n = 0, bck = 0, lrck = 1, data = 0;
    wire bck2, le2, sdo2, bck3, le3, sdo3;
    wire [FIFO_AW:0] dbg_fill;
    wire dbg_slip, dbg_valid, dbg_mute;
    real bck_half = 80.0, bck_half2 = 80.0, mck_half = 20.0;
    int seed = 1, frames = 3000, pattern = 0;
    int switch_at = -1, silence_at = -1, silence_len = 0;
    int clockloss_at = -1, clockloss_len = 0, reset_at = -1;
    logic bck_en = 1, zero_data = 0;

    i2s_top #(.FORMAT_I2S(FORMAT_I2S), .ENABLE_FIFO(1),
              .OS_FACTOR(OS_FACTOR), .ENABLE_OS(OS_FACTOR >= 2),
              .MCK_PER_BCK(`RT_MCK_PER_BCK), .FIFO_ADDR_WIDTH(FIFO_AW),
              .FIFO_PREFILL(PREFILL), .RX_WIDTH(RX_WIDTH),
              .SLOT_BITS(SLOT_BITS), .SLIP_XFADE_LOG2(`RT_XFADE_LOG2)) dut (
        .mck_i(mck), .rst_ni(rst_n), .lrck_i(lrck), .bck_i(bck),
        .data_i(data), .bck2_o(bck2), .le2_o(le2), .sdo2_o(sdo2),
        .bck3_o(bck3), .le3_o(le3), .sdo3_o(sdo3),
        .dbg_fifo_fill_o(dbg_fill), .dbg_slip_o(dbg_slip),
        .dbg_fifo_valid_o(dbg_valid), .dbg_mute_o(dbg_mute));

    always #(mck_half) mck = ~mck;
    always #(bck_half) if (bck_en) bck = ~bck;

    // ---- source -------------------------------------------------------------
    int tx_seq = 1;
    logic [31:0] lfsr;
    function automatic [31:0] xs(input [31:0] s);
        logic [31:0] x; x = s ^ (s << 13); x = x ^ (x >> 17);
        return x ^ (x << 5);
    endfunction
    task automatic send_slot(input logic is_left, input [23:0] word);
        if (FORMAT_I2S) begin
            @(negedge bck); lrck = is_left ? 1'b0 : 1'b1; data = 1'b0;
            for (int i = 23; i >= 24 - RX_WIDTH; i--) begin
                @(negedge bck); data = word[i];
            end
            for (int i = 0; i < SLOT_BITS - 1 - RX_WIDTH; i++) begin
                @(negedge bck); data = 1'b0;
            end
        end else begin
            @(negedge bck); lrck = is_left ? 1'b1 : 1'b0; data = word[23];
            for (int i = 22; i >= 24 - RX_WIDTH; i--) begin
                @(negedge bck); data = word[i];
            end
            for (int i = 0; i < SLOT_BITS - RX_WIDTH; i++) begin
                @(negedge bck); data = 1'b0;
            end
        end
    endtask
    initial begin : source
        forever begin
            logic [23:0] lw, rw; logic zf;
            zf = zero_data || pattern == 2 ||
                 (pattern == 4 && silence_at >= 0 &&
                  tx_seq >= silence_at && tx_seq < silence_at + silence_len);
            lfsr = xs(lfsr);
            case (pattern)
                1: begin lw = lfsr[23:0]; rw = xs(lfsr) >> 8; end
                3: begin lw = tx_seq[0] ? 24'h7FFFFF : 24'h800000;
                         rw = tx_seq[0] ? 24'h800000 : 24'h7FFFFF; end
                default: begin lw = {tx_seq[15:0], 8'h00};
                               rw = {~tx_seq[15:0], 8'h00}; end
            endcase
            if (zf) begin lw = 0; rw = 0; end
            // RX_WIDTH<24: keep sequence in the transmitted top bits.
            send_slot(1'b1, lw);
            send_slot(1'b0, rw);
            tx_seq++;
        end
    end

    // ---- monitor ------------------------------------------------------------
    int out_frames = 0, consumed = 0, repeats = 0, dropped = 0;
    int errors = 0, prev_seq = -1, fill_min = 1 << 30, fill_max = 0;
    int slips = 0, drop_slips = 0, repeat_slips = 0, recenters = 0;
    int last_drop_frame = -100, min_drop_spacing = 1 << 30;
    int valid_tail = 0;
    int seq_skip = 16;  // startup/reset partial-frame capture resync
    logic recenter_d = 0, started = 0;
    always @(posedge mck) begin
        if (started) begin
            if (^dbg_fill === 1'bx || dbg_valid === 1'bx) begin
                if (errors < 5) $display("[RT] X on debug fill=%b valid=%b", dbg_fill, dbg_valid);
                errors++;
            end
            if (dbg_fill > DEPTH) begin
                if (errors < 5) $display("[RT] fill %0d > depth %0d", dbg_fill, DEPTH);
                errors++;
            end
            if (dut.fifo_recenter && !recenter_d) recenters++;
            recenter_d <= dut.fifo_recenter;
            if (dut.fifo_drop) begin
                drop_slips++;
                if (out_frames - last_drop_frame < min_drop_spacing)
                    min_drop_spacing = out_frames - last_drop_frame;
                last_drop_frame = out_frames;
            end
            if (dut.clean_frame_done && dut.fifo_repeat) repeat_slips++;
            if (dbg_slip) slips++;
        end
        if (rst_n && dut.clean_frame_done) begin
            #1;
            out_frames++;
            if (dut.fifo_rd_fill < fill_min) fill_min = dut.fifo_rd_fill;
            if (dut.fifo_rd_fill > fill_max) fill_max = dut.fifo_rd_fill;
            if (started && dut.fifo_output_valid) begin
                consumed++;
                if (seq_skip > 0) seq_skip--;
                if ((pattern == 0 || pattern == 4) && seq_skip == 0 &&
                    dut.fifo_dout[47:24] != 0) begin
                    int seq; seq = dut.fifo_dout[47:32];
                    if (RX_WIDTH >= 16 &&
                        dut.fifo_dout[23:8] !== ~seq[15:0]) begin
                        if (errors < 5) $display("[RT] chan err seq=%0d", seq);
                        errors++;
                    end
                    if (prev_seq >= 0) begin
                        if (seq == prev_seq) repeats++;
                        else if (seq > prev_seq + 1)
                            dropped += seq - prev_seq - 1;
                        else if (seq < prev_seq) begin
                            // Forward jump is drop/recenter; backward is bug
                            // (allow wrap at 65535 and post-reset resync).
                            if (!(prev_seq > 65000 && seq < 1000) &&
                                reset_at < 0) begin
                                if (errors < 5)
                                    $display("[RT] seq backward %0d -> %0d frame=%0d",
                                             prev_seq, seq, out_frames);
                                errors++;
                            end
                        end
                    end
                    prev_seq = seq;
                end
            end
        end
    end

    task automatic wait_out(input int n);
        int target; target = out_frames + n;
        while (out_frames < target) #500;
    endtask

    initial begin : parse_args
        void'($value$plusargs("seed=%d", seed));
        void'($value$plusargs("frames=%d", frames));
        void'($value$plusargs("pattern=%d", pattern));
        void'($value$plusargs("bck_half=%f", bck_half));
        void'($value$plusargs("bck_half2=%f", bck_half2));
        void'($value$plusargs("mck_half=%f", mck_half));
        void'($value$plusargs("switch_at=%d", switch_at));
        void'($value$plusargs("silence_at=%d", silence_at));
        void'($value$plusargs("silence_len=%d", silence_len));
        void'($value$plusargs("clockloss_at=%d", clockloss_at));
        void'($value$plusargs("clockloss_len=%d", clockloss_len));
        void'($value$plusargs("reset_at=%d", reset_at));
        lfsr = seed * 32'h9E3779B1 + 32'h1234567;
        if (lfsr == 0) lfsr = 32'hACE1;
    end
    initial begin : schedule
        #2;
        if (switch_at >= 0) begin
            while (out_frames < switch_at) #500;
            bck_half = bck_half2;
        end
    end
    initial begin : clockloss
        #2;
        if (clockloss_at >= 0) begin
            while (out_frames < clockloss_at) #500;
            bck_en = 0;
            wait_out(clockloss_len);
            bck_en = 1;
        end
    end
    initial begin : midreset
        #2;
        if (reset_at >= 0) begin
            while (out_frames < reset_at) #500;
            rst_n = 0; prev_seq = -1; seq_skip = 16;
            repeat (20) @(posedge mck);
            rst_n = 1;
        end
    end
    initial begin : main
        #1;
        repeat (10) @(posedge mck); rst_n = 1;
        repeat (10) @(posedge mck); rst_n = 0;
        repeat (10) @(posedge mck); rst_n = 1;
        started = 1;
        wait_out(frames);
        // Nominal tail: recovery check.
        bck_half = (SLOT_BITS == 24) ? 106.667 : 80.0;
        bck_en = 1; zero_data = 0;
        wait_out(CENTER + 300);   // allow drain + re-prime to finish
        begin int c0; c0 = consumed; wait_out(200);
              valid_tail = consumed - c0; end
        if (CENTERED && min_drop_spacing < 4 && drop_slips > 1) begin
            $display("[RT] drop spacing %0d < 4 (cooldown violated)",
                     min_drop_spacing);
            errors++;
        end
        if (valid_tail < 195) begin
            $display("[RT] recovery: valid_tail=%0d expected >= %0d primed=%b recenter=%b fill=%0d",
                     valid_tail, 195, dut.fifo_primed,
                     dut.fifo_recenter, dut.fifo_rd_fill);
            errors++;
        end
        if (CENTERED && (dut.fifo_rd_fill > DEPTH * 15 / 16 ||
                         dut.fifo_rd_fill < DEPTH / 8)) begin
            $display("[RT] recovery fill=%0d outside sane band", dut.fifo_rd_fill);
            errors++;
        end
        $display("[RT] seed=%0d pattern=%0d out=%0d consumed=%0d repeats=%0d dropped=%0d slips=%0d drop=%0d repeat=%0d recenters=%0d fill_min=%0d fill_max=%0d fill_end=%0d min_drop_spacing=%0d errors=%0d",
                 seed, pattern, out_frames, consumed, repeats, dropped, slips,
                 drop_slips, repeat_slips, recenters, fill_min, fill_max,
                 dut.fifo_rd_fill, min_drop_spacing, errors);
        if (errors != 0) $fatal(1, "[RT] FAIL errors=%0d", errors);
        $display("[RT] PASS");
        $finish;
    end
    initial begin
        #2000000000;
        $fatal(1, "[RT] timeout out=%0d", out_frames);
    end
endmodule
