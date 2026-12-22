`timescale 1ns/1ps
// Mid-stream reset test: run frames, pulse reset, verify output goes to
// ~zero (mute + cleared state), then resumes cleanly with no X and
// correct DC level after re-lock.
module reset_tb;
    logic mck = 0, rst_n = 0, bck = 0, lrck = 1, data = 0;
    wire bck2, le2, sdo2, bck3, le3, sdo3;
    wire [23:0] dsl, dsr, dil, dir;
    wire [15:0] dol, dor;
    wire dfd, ddu, dfv, dmute;
    wire [12:0] dff;
    i2s_top #(.FORMAT_I2S(1), .ENABLE_FIFO(1), .ENABLE_OS(1), .FIFO_PREFILL(0), .SLIP_XFADE_LOG2(0)) dut (
        .mck_i(mck), .rst_ni(rst_n), .lrck_i(lrck), .bck_i(bck),
        .data_i(data), .bck2_o(bck2), .le2_o(le2), .sdo2_o(sdo2),
        .bck3_o(bck3), .le3_o(le3), .sdo3_o(sdo3),
        .dbg_stage_left_o(dsl), .dbg_stage_right_o(dsr),
        .dbg_dsp_in_left_o(dil), .dbg_dsp_in_right_o(dir),
        .dbg_dsp_left_o(dol), .dbg_dsp_right_o(dor),
        .dbg_frame_done_o(dfd), .dbg_dsp_update_o(ddu),
        .dbg_fifo_fill_o(dff), .dbg_fifo_valid_o(dfv), .dbg_mute_o(dmute));
    always #20 mck = ~mck;
    always #80 bck = ~bck;
    task automatic send_frame(input [23:0] lword, input [23:0] rword);
        for (int slot = 0; slot < 2; slot++) begin
            @(negedge bck);
            lrck = (slot == 0) ? 1'b0 : 1'b1;
            data = 1'b0;
            for (int i = 23; i >= 0; i--) begin
                @(negedge bck);
                data = (slot == 0) ? lword[i] : rword[i];
            end
            for (int i = 0; i < 7; i++) begin
                @(negedge bck);
                data = 1'b0;
            end
        end
    endtask
    int errors = 0;
    int x_seen = 0;
    always @(posedge mck)
        if (rst_n && (^dol === 1'bx || ^dor === 1'bx)) x_seen++;
    initial begin
        rst_n = 0; repeat (20) @(posedge mck);
        rst_n = 1; repeat (20) @(posedge mck);
        rst_n = 0; repeat (10) @(posedge mck);
        rst_n = 1; repeat (5) @(posedge mck);
        for (int f = 0; f < 80; f++) send_frame(24'h400000, -24'h400000);
        if ($signed(dol) < 16000) begin
            errors++;
            $display("[RESET] FAIL pre-reset level %0d", $signed(dol));
        end
        // mid-stream reset pulse
        rst_n = 0;
        repeat (30) @(posedge mck);
        rst_n = 1;
        repeat (100) @(posedge mck);
        if ($signed(dol) > 4 || $signed(dol) < -4) begin
            errors++;
            $display("[RESET] FAIL post-reset not ~zero: %0d", $signed(dol));
        end
        for (int f = 0; f < 80; f++) send_frame(24'h400000, -24'h400000);
        if ($signed(dol) < 16000 || $signed(dor) > -16000) begin
            errors++;
            $display("[RESET] FAIL post-reset level %0d %0d",
                     $signed(dol), $signed(dor));
        end
        if (x_seen != 0) begin
            errors++;
            $display("[RESET] FAIL %0d X samples", x_seen);
        end
        if (errors == 0) $display("[RESET] PASS: mid-stream reset recovery");
        else $fatal(1, "[RESET] FAIL");
        $finish;
    end
    initial begin
        #50000000;
        $fatal(1, "[RESET] timeout");
    end
endmodule
