`timescale 1ns/1ps
// HIL integration sim: PCM56 pipeline + ecp5-JTAGG ILA, capture dsp_out
// samples on the "board", read them back over the JTAGG ER1/ER2 protocol
// (TAP model from ../ecp5-JTAGG/tb), and write build/hil/capture.csv in
// ila_read.py format for sim/hil/ila_capture_to_stage.py to compare
// against the software model. This validates the full capture chain in
// simulation; on hardware the same flow uses dirtyJTAG instead of the
// TAP model.
module pcm56_ila_tb;

    logic mck = 1'b0;
    logic rst_n = 1'b0;
    logic bck = 1'b0;
    logic lrck = 1'b1;
    logic data = 1'b0;
    wire bck2, le2, sdo2, bck3, le3, sdo3;
    logic ila_arm = 1'b0;
    logic ila_trigger = 1'b0;
    wire ila_frozen;

    pcm56_ila_top #(
        .FORMAT_I2S(1), .ENABLE_OS(1), .MCK_PER_BCK(4),
        .CAPTURE_SRC(0), .ILA_DEPTH(64), .ILA_POST(16)
    ) dut (
        .mck_i(mck), .rst_ni(rst_n),
        .lrck_i(lrck), .bck_i(bck), .data_i(data),
        .bck2_o(bck2), .le2_o(le2), .sdo2_o(sdo2),
        .bck3_o(bck3), .le3_o(le3), .sdo3_o(sdo3),
        .ila_arm_i(ila_arm), .ila_trigger_i(ila_trigger),
        .ila_frozen_o(ila_frozen)
    );

    always #20 mck = ~mck;
    always #80 bck = ~bck;

`define JTAG_DUT dut.ila.u_debug
`include "jtag_tap_model.vh"

    // ---- I2S stimulus (same hex format as bittrue) --------------------------
    localparam int MAX_FRAMES = 4096;
    logic [23:0] stim [0:MAX_FRAMES*2];
    int n_frames;
    int tx_idx = 0;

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

    initial begin : source
        $readmemh("build/hil/stimulus.hex", stim);
        n_frames = stim[0];
        forever begin
            logic [23:0] lword, rword;
            if (tx_idx < n_frames) begin
                lword = stim[1 + tx_idx*2];
                rword = stim[1 + tx_idx*2 + 1];
            end else begin
                lword = '0;
                rword = '0;
            end
            send_slot(1'b1, lword);
            send_slot(1'b0, rword);
            tx_idx++;
        end
    end

    task automatic select_ch(input [7:0] ch);
        ir_load(IR_ER2);
        dr_write8(8'h80 | ch);
        ir_load(IR_ER1);
    endtask

    // Burst-read nwords from ILA_DATA into capture.csv (ila_read.py format).
    task automatic burst_to_csv(input int fd, input int nwords,
                                input int trig_offset);
        int w, k;
        logic [31:0] v;
        tck(1'b1, 1'b0);
        tck(1'b0, 1'b0);
        tck(1'b0, 1'b0);
        for (w = 0; w < nwords; w++) begin
            v[0] = `JTAG_DUT.jtto1;
            for (k = 1; k < 32; k++) begin
                tck((w == nwords-1) && (k == 31), 1'b0);
                v[k] = `JTAG_DUT.jtto1;
            end
            $fwrite(fd, "%0d,%08x,%0d\n", w, v, (w == trig_offset) ? 1 : 0);
            if (w != nwords-1) tck(1'b0, 1'b0);
        end
        tck(1'b1, 1'b0);
        tck(1'b0, 1'b0);
    endtask

    logic [31:0] v32;
    int fd;
    int capture_len, trig_offset;

    initial begin
        // Reset-edge sequence (async-reset-dependent state), then arm ILA.
        rst_n = 1'b0;
        repeat (20) @(posedge mck);
        rst_n = 1'b1;
        repeat (20) @(posedge mck);
        rst_n = 1'b0;
        repeat (10) @(posedge mck);
        rst_n = 1'b1;
        repeat (5) @(posedge mck);
        @(negedge mck) ila_arm = 1'b1;
        @(negedge mck) ila_arm = 1'b0;
        // Let the pipeline fill and capture pre-trigger history, then trigger.
        wait (tx_idx > 120);
        @(negedge mck) ila_trigger = 1'b1;
        @(negedge mck) ila_trigger = 1'b0;
        wait (ila_frozen);
        repeat (10) @(posedge mck);
        $display("[HIL] ILA frozen, reading back over JTAGG model");

        tap_reset();
        #(2 * HALF);
        select_ch(8'd4);            // ILA_STATUS (CHANNELS=4)
        dr_read32(v32);
        if (v32[31:24] !== 8'hA6 || !v32[23]) begin
            errors++;
            $display("[HIL] FAIL bad ILA_STATUS %08x", v32);
        end
        capture_len = v32[15:0];
        select_ch(8'd6);            // ILA_STATUS2
        dr_read32(v32);
        trig_offset = v32[23:8];
        $display("[HIL] capture_len=%0d trig_offset=%0d", capture_len, trig_offset);
        select_ch(8'd4);            // rewind
        dr_read32(v32);
        fd = $fopen("build/hil/capture.csv", "w");
        $fwrite(fd, "index,word,trigger\n");
        select_ch(8'd5);            // ILA_DATA
        burst_to_csv(fd, capture_len, trig_offset);
        $fclose(fd);
        if (errors == 0)
            $display("[HIL] PASS: capture written to build/hil/capture.csv");
        else
            $fatal(1, "[HIL] FAIL: %0d errors", errors);
        $finish;
    end

    initial begin
        #100000000;
        $fatal(1, "[HIL] timeout (tx_idx=%0d frozen=%b)", tx_idx, ila_frozen);
    end
endmodule
