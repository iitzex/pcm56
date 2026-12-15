`timescale 1ns/1ps
// Top-level FIFO drift / recentering test for i2s_top.
//
// Input samples carry a sequence number (L = seq<<8, R = ~seq<<8). The
// monitor watches what the clean domain actually consumes each output frame
// (fifo_dout + fifo_output_valid at clean_frame_done) and classifies every
// step as normal (+1), repeat (0) or drop (>1).
//
// Scenarios (rates exaggerated vs. real ppm drift so the 1024-deep FIFO
// reaches its watermarks in simulation time):
//   A nominal rate          : steady +1 steps
//   B input at 0.5x         : repeats, no sequence loss, then recovery
//   C input at 2x to almost_full, then nominal rate:
//                             recentering must bring the fill back down and
//                             output must resume. This is the scenario that
//                             exposes whether fifo_drop actually reduces fill.
module fifo_drift_tb;

    logic mck = 1'b0;
    logic rst_n = 1'b0;
    logic bck = 1'b0;
    logic lrck = 1'b1;
    logic data = 1'b0;
    wire bck2, le2, sdo2, bck3, le3, sdo3;

    real bck_half = 80.0;   // ns; nominal BCK period 160 = MCK(40)/4 in period terms

    i2s_top #(.FORMAT_I2S(1), .ENABLE_FIFO(1), .ENABLE_OS(0)) dut (
        .mck_i(mck), .rst_ni(rst_n),
        .lrck_i(lrck), .bck_i(bck), .data_i(data),
        .bck2_o(bck2), .le2_o(le2), .sdo2_o(sdo2),
        .bck3_o(bck3), .le3_o(le3), .sdo3_o(sdo3)
    );

    always #20 mck = ~mck;
    always #(bck_half) bck = ~bck;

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
            send_slot(1'b0, {tx_seq[15:0], 8'h00});
            send_slot(1'b1, {~tx_seq[15:0], 8'h00});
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

    always @(posedge mck) begin
        if (rst_n && dut.clean_frame_done) begin
            // clean_frame_done / fifo_drop / fifo_repeat are pre-edge values here;
            // fifo_dout / fifo_output_valid update on this edge, sample after.
            drop_pre = dut.fifo_drop;
            #1;
            out_frames++;
            fill_now = (dut.jitter_fifo.wr_ptr - dut.jitter_fifo.rd_ptr) & 11'h7FF;
            if (fill_now >= 1000 && out_frames % 50 == 0)
                $display("[DRIFT] dbg frame=%0d fill=%0d af=%b af_s2=%b drop=%b valid=%b wr_fill=%0d",
                         out_frames, fill_now, dut.fifo_almost_full, dut.fifo_af_s2,
                         drop_pre, dut.fifo_output_valid,
                         dut.jitter_fifo.wr_fill);
            if (fill_now > fill_max) fill_max = fill_now;
            if (monitor_on && dut.fifo_output_valid) begin
                int seq;
                seq = dut.fifo_dout[47:32];
                if (seq != 0) begin
                    if (dut.fifo_dout[23:8] !== ~seq[15:0]) chan_errors++;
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

        // ---- A: nominal -----------------------------------------------------
        wait_out_frames(80);
        monitor_on = 1'b1;
        reset_counters;
        wait_out_frames(100);
        $display("[DRIFT] A nominal: consumed=%0d repeats=%0d drops=%0d fill=%0d",
                 consumed, repeats, dropped_samples, fill_now);
        verdict(consumed >= 98 && repeats == 0 && dropped_samples == 0,
                "A nominal rate is steady");

        // ---- B: slow input 0.5x, then recovery ------------------------------
        reset_counters;
        bck_half = 160.0;
        wait_out_frames(200);
        $display("[DRIFT] B slow 0.5x: consumed=%0d repeats=%0d drops=%0d fill=%0d",
                 consumed, repeats, dropped_samples, fill_now);
        verdict(repeats >= 50 && dropped_samples == 0,
                "B slow input repeats without sequence loss");
        bck_half = 80.0;
        wait_out_frames(30);               // let fill rebuild past watermark
        reset_counters;
        wait_out_frames(100);
        $display("[DRIFT] B recovery: consumed=%0d repeats=%0d drops=%0d fill=%0d",
                 consumed, repeats, dropped_samples, fill_now);
        verdict(consumed >= 98 && repeats == 0 && dropped_samples == 0,
                "B recovery to nominal");

        // ---- C: fast input 2x to almost_full, then nominal ------------------
        reset_counters;
        bck_half = 40.0;
        begin : fill_phase
            int guard;
            guard = 0;
            while (fill_now < 1016 && guard < 4000) begin
                wait_out_frames(10);
                guard += 10;
            end
        end
        $display("[DRIFT] C fill: fill=%0d fill_max=%0d consumed=%0d drops=%0d",
                 fill_now, fill_max, consumed, dropped_samples);
        verdict(fill_now >= 1016, "C fast input reaches almost_full watermark");

        bck_half = 80.0;                   // back to nominal: must recenter
        // Drops are rate-limited (1 per 16 frames) with hysteresis to half
        // depth, so full recentering takes ~8000 frames. Output must keep
        // flowing throughout, not mute.
        reset_counters;
        begin : recenter_phase
            int guard;
            guard = 0;
            while (fill_now > 515 && guard < 14000) begin
                wait_out_frames(100);
                guard += 100;
            end
            $display("[DRIFT] C recenter: frames=%0d consumed=%0d drops=%0d fill=%0d",
                     guard, consumed, dropped_samples, fill_now);
            verdict(consumed >= guard - 2,
                    "C output keeps flowing while recentering");
            verdict(fill_now <= 515,
                    "C fill recenters to half depth at nominal rate");
        end
        reset_counters;
        wait_out_frames(100);
        $display("[DRIFT] C nominal-after-full: consumed=%0d/100 repeats=%0d drops=%0d fill=%0d",
                 consumed, repeats, dropped_samples, fill_now);
        verdict(consumed >= 98 && dropped_samples == 0,
                "C steady nominal after recentering");

        verdict(seq_errors == 0 && chan_errors == 0,
                "sequence/channel integrity throughout");

        if (failures != 0)
            $fatal(1, "[DRIFT] FAIL: %0d scenario(s) failed", failures);
        $display("[DRIFT] PASS: all scenarios");
        $finish;
    end

    initial begin
        #200000000;
        $fatal(1, "[DRIFT] timeout (out_frames=%0d fill=%0d)", out_frames, fill_now);
    end
endmodule
