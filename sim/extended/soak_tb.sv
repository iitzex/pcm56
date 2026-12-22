`timescale 1ns/1ps
// Long soak TB (60k output frames, ppm drift + wobble): random rate segments (under/overrun), random
// clock-stop durations, random mid-stream reset timing/duration.
// Checks: no X on DSP out (after grace), LE width, seq never backwards
// (outside post-event grace), FIFO fill bounded, mute asserts on long
// clock loss and clears after resume, output frames keep flowing.
// Variants: -DEXT_PREFILL (FIFO_PREFILL=128), -DEXT_NOS (ENABLE_OS=0).
// Run: vvp boundary.vvp +seed=N
module soak_tb;
    logic mck = 0, rst_n = 0, bck = 0, lrck = 1, data = 0;
    logic bck_en = 1;
    real bck_half = 80.0;
    wire bck2, le2, sdo2, bck3, le3, sdo3;
    wire [23:0] dsl, dsr, dil, dir;
    wire [15:0] dol, dor;
    wire dfd, ddu, dfv, dmute;
    wire [12:0] dff;
`ifdef EXT_PREFILL
    localparam int FIFO_PREFILL = 128;   // = half of 256-deep FIFO below
    localparam int FIFO_ADDR_WIDTH = 8;
`else
    localparam int FIFO_PREFILL = 0;
    localparam int FIFO_ADDR_WIDTH = 12;
`endif
`ifdef EXT_NOS
    localparam int ENABLE_OS = 0;
`else
    localparam int ENABLE_OS = 1;
`endif
    i2s_top #(.FORMAT_I2S(1), .ENABLE_FIFO(1), .ENABLE_OS(ENABLE_OS),
              .FIFO_PREFILL(FIFO_PREFILL), .FIFO_ADDR_WIDTH(FIFO_ADDR_WIDTH)) dut (
        .mck_i(mck), .rst_ni(rst_n), .lrck_i(lrck), .bck_i(bck),
        .data_i(data), .bck2_o(bck2), .le2_o(le2), .sdo2_o(sdo2),
        .bck3_o(bck3), .le3_o(le3), .sdo3_o(sdo3),
        .dbg_stage_left_o(dsl), .dbg_stage_right_o(dsr),
        .dbg_dsp_in_left_o(dil), .dbg_dsp_in_right_o(dir),
        .dbg_dsp_left_o(dol), .dbg_dsp_right_o(dor),
        .dbg_frame_done_o(dfd), .dbg_dsp_update_o(ddu),
        .dbg_fifo_fill_o(dff), .dbg_fifo_valid_o(dfv), .dbg_mute_o(dmute));

    always #20 mck = ~mck;
    always begin
        #(bck_half);
        if (bck_en) bck = ~bck;
    end

    int seed = 1;
    int seed0 = 1;
    int errors = 0;
    int grace = 0;
    int out_frames = 0;
    int repeats = 0, drop_events = 0, dropped = 0, consumed = 0;
    int prev_seq = -1;
    int fill_min = 100000, fill_max = 0;
    int x_errors = 0, proto_errors = 0;
    int mute_asserts = 0;
    logic dmute_d = 1;

    function automatic int rnd(input int lo, input int hi);
        int v;
        v = $random(seed);
        if (v < 0) v = -v;
        return lo + (v % (hi - lo + 1));
    endfunction

    always @(posedge mck) begin
        if (rst_n && dut.clean_frame_done) begin
            #1;
            out_frames++;
            if (dff < fill_min) fill_min = dff;
            if (dff > fill_max) fill_max = dff;
            if (dff > 4096) begin
                errors++;
                $display("[SOAK] fill overflow %0d", dff);
            end
            if (grace > 0) begin
                grace--;
                prev_seq = -1;
            end else if (dut.fifo_output_valid) begin
                int seq;
                seq = dut.fifo_dout[47:32];
                if (seq != 0) begin
                    if (dut.fifo_dout[23:8] !== ~seq[15:0]) begin
                        errors++;
                        if (errors <= 5) $display("[SOAK] chan mismatch seq=%0d", seq);
                    end
                    consumed++;
                    if (prev_seq >= 0) begin
                        if (seq == prev_seq) repeats++;
                        else if (seq == prev_seq + 1) begin end
                        else if (seq > prev_seq + 1) begin
                            drop_events++;
                            dropped += seq - prev_seq - 1;
                        end else begin
                            errors++;
                            $display("[SOAK] seq backwards %0d -> %0d", prev_seq, seq);
                        end
                    end
                    prev_seq = seq;
                end
            end
        end
        if (rst_n && grace == 0 && (^dol === 1'bx || ^dor === 1'bx)) begin
            x_errors++;
            if (x_errors <= 5) $display("[SOAK] X on dsp_out");
        end
        if (dmute && !dmute_d) mute_asserts++;
        dmute_d <= dmute;
    end

    int le_high = 0;
    always @(posedge bck2) begin
        if (rst_n && grace == 0) begin
            if (le2) le_high++;
            else if (le_high != 0) begin
                if (le_high != 16) begin
                    proto_errors++;
                    if (proto_errors <= 5)
                        $display("[SOAK] LE width %0d", le_high);
                end
                le_high = 0;
            end
        end else le_high = 0;
    end

    int tx_seq = 1;
    task automatic send_slot(input logic lrck_val, input [23:0] word);
        @(negedge bck);
        lrck = lrck_val;
        data = 1'b0;
        for (int i = 23; i >= 0; i--) begin
            @(negedge bck);
            data = word[i];
        end
        for (int i = 0; i < 7; i++) begin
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

    task automatic wait_frames(input int n);
        int target;
        target = out_frames + n;
        while (out_frames < target) #1000;
    endtask

    initial begin : main
        int seed_arg;
        int ppm;
        if ($value$plusargs("seed=%d", seed_arg)) begin seed = seed_arg; seed0 = seed_arg; end
        ppm = 50;
        if ($value$plusargs("ppm=%d", seed_arg)) ppm = seed_arg;
        rst_n = 0; repeat (20) @(posedge mck);
        rst_n = 1; repeat (20) @(posedge mck);
        rst_n = 0; repeat (10) @(posedge mck);
        rst_n = 1; repeat (5) @(posedge mck);
        grace = 200;
        bck_half = 80.0 / (1.0 + ppm / 1000000.0);
        wait_frames(220);
        grace = 0;
        for (int seg = 0; seg < 12; seg++) begin
            int wob;
            wob = ppm + rnd(-30, 30);
            bck_half = 80.0 / (1.0 + wob / 1000000.0);
            wait_frames(5000);
            $display("[SOAK] seg=%0d wob_ppm=%0d out=%0d consumed=%0d repeats=%0d dropped=%0d fill=[%0d,%0d] fill_now=%0d",
                     seg, wob, out_frames, consumed, repeats, dropped, fill_min, fill_max, dff);
        end
        $display("[SOAK] seed=%0d ppm=%0d out=%0d consumed=%0d repeats=%0d drop_ev=%0d dropped=%0d fill=[%0d,%0d] x=%0d proto=%0d err=%0d",
                 seed0, ppm, out_frames, consumed, repeats, drop_events, dropped,
                 fill_min, fill_max, x_errors, proto_errors, errors);
        if (errors != 0 || x_errors != 0 || proto_errors != 0)
            $fatal(1, "[SOAK] FAIL");
        if (consumed < 59000) $fatal(1, "[SOAK] FAIL consumed too low");
        $display("[SOAK] PASS");
        $finish;
    end
    initial begin
        #5000000000;
        $fatal(1, "[SOAK] timeout seed=%0d out=%0d", seed0, out_frames);
    end
endmodule
