`timescale 1ns/1ps
// Top-level FIFO drift / recentering test for i2s_top.
//
// Input samples carry a sequence number (L = seq<<8, R = ~seq<<8). The
// monitor watches what the clean domain actually consumes each output frame
// (fifo_dout + fifo_output_valid at clean_frame_done) and classifies every
// step as normal (+1), repeat (0) or drop (>1).
//
// Tier 0 centered configuration at reduced depth (256, prefill 128,
// watermarks 64/192, gross 240) so scenarios run in simulation time;
// production depth is 4096 with the same ratios.
//   A nominal               : primed at center, steady, no slips
//   B input 0.5x            : fill falls to low watermark, single-slip
//                             repeats at deficit rate, no sequence loss
//   C input ~1.11x          : fill rises to high watermark, single-slip
//                             drops, fill hovers at watermark (no burst
//                             recenter to half depth)
//   D input 2x (gross)      : bulk recenter under mute to center
//   E digital silence       : off-center fill drains + re-primes
//   F clock loss            : mute, drain + re-prime, resume centered
module fifo_drift_tb;

    logic mck = 1'b0;
    logic rst_n = 1'b0;
    logic bck = 1'b0;
    logic lrck = 1'b1;
    logic data = 1'b0;
    wire bck2, le2, sdo2, bck3, le3, sdo3;

    real bck_half = 80.0;   // ns; nominal BCK period 160 = MCK(40)/4 in period terms

    i2s_top #(.FORMAT_I2S(1), .ENABLE_FIFO(1), .ENABLE_OS(0),
              .FIFO_ADDR_WIDTH(8)) dut (
        .mck_i(mck), .rst_ni(rst_n),
        .lrck_i(lrck), .bck_i(bck), .data_i(data),
        .bck2_o(bck2), .le2_o(le2), .sdo2_o(sdo2),
        .bck3_o(bck3), .le3_o(le3), .sdo3_o(sdo3)
    );

    always #20 mck = ~mck;
    logic bck_en = 1'b1;
    logic zero_data = 1'b0;
    always #(bck_half) if (bck_en) bck = ~bck;

    // ---- I2S source: sequence-numbered frames ------------------------------
    int tx_seq = 1;
    task automatic send_slot(input logic lrck_val, input [23:0] word);
        @(negedge bck);
        lrck = lrck_val;
        data = 1'b0;                       // I2S 1-bit delay
        for (int i = 23; i >= 0; i--) begin
            @(negedge bck);
            data = word[i];
        end
        for (int i = 0; i < 7; i++) begin   // 1 + 24 + 7 = 32 BCK per slot
            @(negedge bck);
            data = 1'b0;
        end
    endtask

    initial begin : source
        forever begin
            begin logic zf; zf = zero_data;
            send_slot(1'b0, zf ? 24'd0 : {tx_seq[15:0], 8'h00});
            send_slot(1'b1, zf ? 24'd0 : {~tx_seq[15:0], 8'h00});
            end
            tx_seq++;
        end
    end

    // ---- consumption monitor ------------------------------------------------
    int out_frames = 0;
    int consumed = 0;          // valid consumptions since counter reset
    int repeats = 0, drop_events = 0, dropped_samples = 0;
    int seq_errors = 0, chan_errors = 0;
    int prev_seq = -1;
    int fill_now = 0, fill_max = 0;
    logic monitor_on = 1'b0;
    logic drop_pre = 1'b0;
    int wr_cnt=0, drop_cnt=0, recenter_cnt=0;
    logic recenter_d=0;
    always @(posedge mck) begin recenter_d<=dut.fifo_recenter; if (dut.fifo_recenter && !recenter_d) recenter_cnt++; end
    always @(posedge bck) if (dut.fifo_wr_en) wr_cnt++;
    always @(posedge mck) if (dut.fifo_drop) drop_cnt++;

    always @(posedge mck) begin
        if (rst_n && dut.clean_frame_done) begin
            // clean_frame_done / fifo_drop / fifo_repeat are pre-edge values here;
            // fifo_dout / fifo_output_valid update on this edge, sample after.
            drop_pre = dut.fifo_drop;
            #1;
            out_frames++;
            fill_now = (dut.jitter_fifo.wr_ptr - dut.jitter_fifo.rd_ptr) & 9'h1FF;
            if (fill_now > fill_max) fill_max = fill_now;
            if (monitor_on && dut.fifo_output_valid) begin
                int seq;
                seq = dut.fifo_dout[47:32];
                if (seq != 0) begin
                    if (dut.fifo_dout[23:8] !== ~seq[15:0]) begin chan_errors++; $display("[DRIFT] chan err seq=%0d r=%h frame=%0d", seq, dut.fifo_dout[23:8], out_frames); end
                    consumed++;
                    if (prev_seq >= 0) begin
                        if (seq == prev_seq) repeats++;
                        else if (seq == prev_seq + 1) begin end
                        else if (seq > prev_seq + 1) begin
                            drop_events++;
                            dropped_samples += seq - prev_seq - 1;
                        end else begin
                            seq_errors++;
                            $display("[FAIL] seq went backwards %0d -> %0d", prev_seq, seq);
                        end
                    end
                    prev_seq = seq;
                end
            end
        end
    end

    task automatic reset_counters;
        consumed = 0; repeats = 0; drop_events = 0; dropped_samples = 0;
        fill_max = fill_now;
    endtask

    task automatic wait_out_frames(input int n);
        int target;
        target = out_frames + n;
        while (out_frames < target) #1000;
    endtask

    int failures = 0;
    task automatic verdict(input logic ok, input string what);
        $display("[DRIFT] %s: %s", ok ? "PASS" : "FAIL", what);
        if (!ok) failures++;
    endtask

    initial begin
        repeat (10) @(posedge mck);
        rst_n = 1'b1;

        // ---- A: nominal, primed at center ----------------------------------
        wait_out_frames(200);              // prefill 128 + margin
        monitor_on = 1'b1;
        reset_counters;
        wait_out_frames(100);
        $display("[DRIFT] A nominal: consumed=%0d repeats=%0d drops=%0d fill=%0d",
                 consumed, repeats, dropped_samples, fill_now);
        verdict(consumed >= 98 && repeats == 0 && dropped_samples == 0 &&
                fill_now >= 110 && fill_now <= 146,
                "A primed at center, nominal steady, no slips");

        // ---- B: slow 0.5x: single-slip repeats at low watermark ------------
        reset_counters;
        bck_half = 160.0;
        wait_out_frames(400);
        $display("[DRIFT] B slow 0.5x: consumed=%0d repeats=%0d drops=%0d fill=%0d",
                 consumed, repeats, dropped_samples, fill_now);
        verdict(repeats >= 50 && dropped_samples == 0 &&
                fill_now >= 40 && fill_now <= 90,
                "B repeats at low watermark, no sequence loss");
        bck_half = 80.0;
        wait_out_frames(200);              // fill rebuilds toward center
        reset_counters;
        wait_out_frames(100);
        verdict(consumed >= 98 && repeats == 0 && dropped_samples == 0,
                "B recovery to nominal");

        // ---- C: fast ~1.11x: single-slip drops at high watermark ----------
        reset_counters;
        bck_half = 72.0;
        wait_out_frames(1200);
        $display("[DRIFT] C fast 1.11x: consumed=%0d repeats=%0d drops=%0d fill=%0d wr=%0d drop_pulses=%0d",
                 consumed, repeats, dropped_samples, fill_now, wr_cnt, drop_cnt);
        verdict(dropped_samples >= 3 && repeats == 0 &&
                fill_now >= 170 && fill_now <= 215,
                "C single-slip drops, fill hovers at high watermark");
        bck_half = 80.0;
        wait_out_frames(50);
        reset_counters;
        wait_out_frames(100);
        verdict(consumed >= 98 && dropped_samples == 0,
                "C steady nominal after fast input (no burst recenter)");

        // ---- D: gross 2x: bulk recenter under mute --------------------------
        reset_counters;
        bck_half = 26.667;
        wait_out_frames(300);
        bck_half = 80.0;
        wait_out_frames(200);
        $display("[DRIFT] D gross: consumed=%0d drops=%0d fill=%0d recenter=%b armed=%b primed=%b",
                 consumed, dropped_samples, fill_now, dut.fifo_recenter, dut.drop_armed, dut.fifo_primed);
        $display("[DRIFT] D recenter entries=%0d", recenter_cnt);
        verdict(recenter_cnt >= 1 && fill_now <= 215,
                "D gross transient bulk-recenters under mute");
        reset_counters;
        wait_out_frames(100);
        verdict(consumed >= 98 && dropped_samples == 0,
                "D steady nominal after gross recenter");

        // ---- E: digital silence recenter ------------------------------------
        // Push fill off-center first (fast), then silence at nominal rate.
        bck_half = 72.0;
        wait_out_frames(900);
        bck_half = 80.0;
        begin int s0; s0 = tx_seq; while (tx_seq == s0) #100; end
        zero_data = 1'b1;
        wait_out_frames(2600);             // >2048 silent frames + re-prime
        begin int s0; s0 = tx_seq; while (tx_seq == s0) #100; end
        zero_data = 1'b0;
        wait_out_frames(200);
        $display("[DRIFT] E silence: fill=%0d", fill_now);
        verdict(fill_now >= 100 && fill_now <= 160,
                "E digital silence drains and re-primes to center");
        prev_seq = -1;                     // seq jumped across silence drain
        reset_counters;
        wait_out_frames(100);
        verdict(consumed >= 98 && repeats == 0 && dropped_samples == 0,
                "E steady nominal after silence");

        // ---- F: clock loss ---------------------------------------------------
        bck_en = 1'b0;
        wait_out_frames(100);              // watchdog mute + drain
        verdict(dut.dbg_mute_o === 1'b1, "F clock loss mutes");
        bck_en = 1'b1;
        wait_out_frames(300);              // re-prime to center
        $display("[DRIFT] F clock loss: fill=%0d mute=%b", fill_now, dut.dbg_mute_o);
        verdict(fill_now >= 100 && fill_now <= 160 && dut.dbg_mute_o === 1'b0,
                "F resume centered after clock loss");
        prev_seq = -1;
        reset_counters;
        wait_out_frames(100);
        verdict(consumed >= 98 && repeats == 0 && dropped_samples == 0,
                "F steady nominal after clock loss");

        $display("[DRIFT] seq_errors=%0d chan_errors=%0d", seq_errors, chan_errors);
        verdict(seq_errors == 0 && chan_errors == 0,
                "sequence/channel integrity throughout");

        if (failures != 0)
            $fatal(1, "[DRIFT] FAIL: %0d scenario(s) failed", failures);
        $display("[DRIFT] PASS: all scenarios");
        $finish;
    end

    initial begin
        #400000000;
        $fatal(1, "[DRIFT] timeout (out_frames=%0d fill=%0d)", out_frames, fill_now);
    end
endmodule
