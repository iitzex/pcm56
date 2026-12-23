`timescale 1ns/1ps
// Coverage harness for sim/hil/pcm56_ila_top.sv (OS4-HIL wrapper).
// Drives the I2S input and waits for the auto-arm / auto-trigger capture
// freeze, exercising the wrapper's arm/trigger/sample logic, probe wiring
// and the CALIB_WR_PORTS port hookup. JTAGG-internal state machines are
// covered by the ecp5-JTAGG repo's own tests and are outside this gate;
// jtagg_calib_loader internals are covered by cov_unit (same source file).
// Variants (runner): -DOS4=1 (4x datapath), -DCOV_SRC=1/2 (sample source).
module cov_hil;

`ifndef COV_SRC
 `define COV_SRC 0
`endif

    logic mck = 0, rst_n = 0, bck = 0, lrck = 1, data = 0;
    wire bck2, le2, sdo2, bck3, le3, sdo3;
    wire ila_frozen = dut.ila_frozen_int;

    pcm56_ila_top #(
        .FORMAT_I2S(1), .ENABLE_OS(1), .MCK_PER_BCK(4),
        .CAPTURE_SRC(`COV_SRC), .ILA_DEPTH(64), .ILA_POST(16),
        .AUTO_ARM(1), .AUTO_TRIGGER_SAMPLES(48)
    ) dut (
        .mck_i(mck), .rst_ni(rst_n),
        .lrck_i(lrck), .bck_i(bck), .data_i(data),
        .bck2_o(bck2), .le2_o(le2), .sdo2_o(sdo2),
        .bck3_o(bck3), .le3_o(le3), .sdo3_o(sdo3)
    );

    always #20 mck = ~mck;

    int tx_idx = 0;
    logic [31:0] lfsr_l = 32'hACE1ACE1, lfsr_r = 32'h12345678;
    function automatic [31:0] xs(input [31:0] s);
        logic [31:0] x; x = s ^ (s << 13); x = x ^ (x >> 17);
        return x ^ (x << 5);
    endfunction

    task automatic send_slot(input logic is_left, input [23:0] word);
        @(negedge bck);
        lrck = is_left ? 1'b0 : 1'b1;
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

    // Phased stimulus: nominal -> fast burst (fifo slams full: fill[12],
    // overflow) -> slow (drain, repeat slips) -> silence (mute recenter).
    // ER2 calibration images are injected over the (public) ER2 wires so
    // the loader -> i2s_top -> calib_regs -> probe4 path is exercised.
    real bck_half = 80.0;
    logic bck_run = 1;
    always #(bck_half) if (bck_run) bck = ~bck;

    task automatic send_frame(input [23:0] l, input [23:0] r);
        send_slot(1'b1, l);
        send_slot(1'b0, r);
        tx_idx++;
    endtask

    // ER2 commit: toggle the wire with the 7-bit payload held stable.
    task automatic er2_commit(input [6:0] v);
        dut.er2_wdata = v;
        #1;
        dut.er2_wr_toggle = ~dut.er2_wr_toggle;
        #1;
        repeat (5) @(posedge mck);
    endtask

    task automatic er2_image(input [3:0] a, input [23:0] d);
        logic [27:0] w;
        begin
            w = {a, d};
            er2_commit(7'h60);
            for (int k = 0; k < 4; k++) er2_commit(w[7*k +: 7]);
        end
    endtask

    logic [23:0] cals [0:6];
    initial begin : source
        forever begin
            lfsr_l = xs(lfsr_l); lfsr_r = xs(lfsr_r);
            send_frame(lfsr_l[23:0], lfsr_r[23:0]);
        end
    end

    initial begin : phase
        rst_n = 0;
        repeat (20) @(posedge mck);
        rst_n = 1;
        repeat (3000) @(negedge bck);            // nominal, primed
        bck_half = 8.0;                          // burst: fill -> full
        repeat (1200) @(negedge bck);
        bck_half = 80.0;
        repeat (300) @(negedge bck);
        // ER2 calibration writes (all addresses, varied payloads)
        cals[0]=24'hA5A5A5; cals[1]=24'h5A5A5A; cals[2]=24'h000001;
        cals[3]=24'h7FFFFF; cals[4]=24'h800000; cals[5]=24'hC3C3C3;
        cals[6]=24'h3C3C3C;
        for (int p = 0; p < 7; p++) begin
            for (int a = 0; a < 13; a++) begin
                er2_image(a[3:0], cals[p]);
            end
        end
        bck_half = 140.0;                        // slow: drain / repeats
        repeat (2500) @(negedge bck);
        bck_half = 80.0;
        repeat (2000) @(negedge bck);
        bck_run = 0;                             // clock loss -> mute watchdog
        repeat (8000) @(posedge mck);
        bck_run = 1;
        repeat (2000) @(negedge bck);
        // mid-stream reset (rst_ni 1->0->1) after the capture has frozen
        rst_n = 0;
        repeat (20) @(posedge mck);
        rst_n = 1;
        repeat (20000) @(negedge bck);
        $display("[COV-HIL] done tx_idx=%0d frozen=%b", tx_idx, ila_frozen);
        $finish;
    end

    initial begin #600000000; $fatal(1, "cov_hil timeout (frozen=%b tx=%0d)",
                                  ila_frozen, tx_idx); end
endmodule
