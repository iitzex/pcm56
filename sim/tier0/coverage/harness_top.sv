`timescale 1ns/1ps
// Supplemental top harness (coverage only): parameterizations no existing
// TB instantiates: ENABLE_FIFO=0 (OS + NOS/LJ + INV_BCK), centered small
// FIFO with SLIP_XFADE_LOG2=7/DC_BLOCK/CALIB presets, OS4+MCK_PER_BCK=8,
// FIFO_PREFILL>0 but != center. Shared I2S-ish stimulus; LJ instance gets
// same pins (format mismatch is fine for line coverage of top generate).
module harness_top;
    logic mck = 0, rst_n = 0, bck = 0, lrck = 1, data = 0;
    logic bck_en = 1;
    real bck_half = 80.0;
    always #20 mck = ~mck;                       // 256Fs nominal
    always begin #(bck_half); if (bck_en) bck = ~bck; end
    wire [5:0] b2, l2, s2, b3, l3, s3;

    i2s_top #(.FORMAT_I2S(1), .ENABLE_FIFO(0), .ENABLE_OS(1), .INV_BCK(1),
              .SLIP_XFADE_LOG2(2)) dut_nofifo_os (
        .mck_i(mck), .rst_ni(rst_n), .lrck_i(lrck), .bck_i(bck), .data_i(data),
        .bck2_o(b2[0]), .le2_o(l2[0]), .sdo2_o(s2[0]),
        .bck3_o(b3[0]), .le3_o(l3[0]), .sdo3_o(s3[0]));
    i2s_top #(.FORMAT_I2S(0), .ENABLE_FIFO(0), .ENABLE_OS(0), .INV_BCK(0),
              .SLIP_XFADE_LOG2(0), .DC_BLOCK(1)) dut_nofifo_nos (
        .mck_i(mck), .rst_ni(rst_n), .lrck_i(lrck), .bck_i(bck), .data_i(data),
        .bck2_o(b2[1]), .le2_o(l2[1]), .sdo2_o(s2[1]),
        .bck3_o(b3[1]), .le3_o(l3[1]), .sdo3_o(s3[1]));
    // centered (prefill=-1 => half of 64), xfade clamp log2=7, dc+calib on
    i2s_top #(.FORMAT_I2S(1), .ENABLE_FIFO(1), .ENABLE_OS(1),
              .FIFO_ADDR_WIDTH(6), .FIFO_PREFILL(-1), .SLIP_XFADE_LOG2(7),
              .DC_BLOCK(1), .CALIB_INIT_CTRL(15),
              .CAL_OFF_L_Q8(256), .CAL_OFF_R_Q8(-256),
              .CAL_GLITCH_L_Q8(512), .CAL_GLITCH_R_Q8(-512)) dut_centered (
        .mck_i(mck), .rst_ni(rst_n), .lrck_i(lrck), .bck_i(bck), .data_i(data),
        .bck2_o(b2[2]), .le2_o(l2[2]), .sdo2_o(s2[2]),
        .bck3_o(b3[2]), .le3_o(l3[2]), .sdo3_o(s3[2]));
    // prefill 10 of 64 (centered mode, prefill != center), NOS
    i2s_top #(.FORMAT_I2S(1), .ENABLE_FIFO(1), .ENABLE_OS(0),
              .FIFO_ADDR_WIDTH(6), .FIFO_PREFILL(10),
              .SLIP_XFADE_LOG2(1)) dut_prefill10 (
        .mck_i(mck), .rst_ni(rst_n), .lrck_i(lrck), .bck_i(bck), .data_i(data),
        .bck2_o(b2[3]), .le2_o(l2[3]), .sdo2_o(s2[3]),
        .bck3_o(b3[3]), .le3_o(l3[3]), .sdo3_o(s3[3]));
    // OS4 explicit + MCK_PER_BCK=8 (mck actually 256Fs here; scheduling
    // mismatch only affects data, generate/line paths still exercised)
    i2s_top #(.FORMAT_I2S(1), .ENABLE_FIFO(1), .ENABLE_OS(1), .OS_FACTOR(4),
              .MCK_PER_BCK(8), .FIFO_ADDR_WIDTH(6), .FIFO_PREFILL(0),
              .OS4_LE_LOW2(1), .SLIP_XFADE_LOG2(0)) dut_os4_8 (
        .mck_i(mck), .rst_ni(rst_n), .lrck_i(lrck), .bck_i(bck), .data_i(data),
        .bck2_o(b2[4]), .le2_o(l2[4]), .sdo2_o(s2[4]),
        .bck3_o(b3[4]), .le3_o(l3[4]), .sdo3_o(s3[4]));
    // OS_FACTOR=1 explicit (NOS despite ENABLE_OS=1), RX_WIDTH=16 SLOT=24
    i2s_top #(.FORMAT_I2S(1), .ENABLE_FIFO(1), .ENABLE_OS(1), .OS_FACTOR(1),
              .RX_WIDTH(16), .SLOT_BITS(24), .FIFO_ADDR_WIDTH(6),
              .FIFO_PREFILL(-1), .NS2_HPDF(0)) dut_os1_rx16 (
        .mck_i(mck), .rst_ni(rst_n), .lrck_i(lrck), .bck_i(bck), .data_i(data),
        .bck2_o(b2[5]), .le2_o(l2[5]), .sdo2_o(s2[5]),
        .bck3_o(b3[5]), .le3_o(l3[5]), .sdo3_o(s3[5]));

    task automatic send_frame(input [23:0] l, input [23:0] r);
        int slot, i;
        for (slot = 0; slot < 2; slot++) begin
            @(negedge bck); lrck = (slot == 1); data = 0;
            for (i = 23; i >= 0; i--) begin
                @(negedge bck); data = (slot == 0) ? l[i] : r[i];
            end
            for (i = 0; i < 7; i++) begin @(negedge bck); data = 0; end
        end
    endtask
    task automatic send_n(input int n, input int mode);
        int i;
        for (i = 0; i < n; i++) begin
            if (mode == 0)      send_frame(i * 12345, -i * 54321);       // ramp
            else if (mode == 1) send_frame(24'd0, 24'd0);                // silence
            else if (mode == 2) send_frame(24'h7FFFFF, 24'h800000);      // rails
            else                send_frame($random, $random);            // random
        end
    endtask

    initial begin
        repeat (20) @(posedge mck); rst_n = 1;
        send_n(200, 0);                 // prime centered FIFOs, steady
        bck_half = 40.0; send_n(300, 3);   // fast input: fill up, drop/gross
        bck_half = 160.0; send_n(300, 0);  // slow input: drain, repeat
        bck_half = 80.0; send_n(100, 2);   // rails through xfade/dc/calib
        send_n(2200, 1);                // digital silence >2048: recenter req
        send_n(200, 0);                 // resume after silence
        bck_en = 0;                     // clock loss > mute timeout
        repeat (6000) @(posedge mck);
        bck_en = 1; send_n(300, 0);     // resume, re-prime
        rst_n = 0; repeat (50) @(posedge mck); rst_n = 1;  // mid-stream reset
        send_n(300, 3);
        $display("[HARNESS-TOP] done b2=%b l2=%b s2=%b", b2, l2, s2);
        $finish;
    end
    initial begin #200000000; $fatal(1, "harness_top timeout"); end
endmodule
