`timescale 1ns/1ps
// Clock-loss watchdog test: feed I2S frames, stop BCK/LRCK, expect mute
// (dbg_mute_o) within the timeout and DSP output decay to ~zero; resume
// BCK and expect unmute.
module clock_loss_tb;
    logic mck = 0, rst_n = 0, bck = 0, lrck = 1, data = 0;
    logic bck_en = 1;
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
    always begin
        #80;
        if (bck_en) bck = ~bck;
    end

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
    initial begin
        rst_n = 0; repeat (20) @(posedge mck);
        rst_n = 1; repeat (20) @(posedge mck);
        rst_n = 0; repeat (10) @(posedge mck);
        rst_n = 1; repeat (5) @(posedge mck);
        fork
            begin
                for (int f = 0; f < 60; f++)
                    send_frame(24'h400000, -24'h400000);
                // stop the source clock
                bck_en = 0;
            end
        join_none
        wait (!dmute);
        $display("[MUTE] unmuted while source running");
        wait (dmute);
        $display("[MUTE] mute asserted after clock loss");
        repeat (2000) @(posedge mck);
        if ($signed(dol) > 2 || $signed(dol) < -2 ||
            $signed(dor) > 2 || $signed(dor) < -2) begin
            errors++;
            $display("[MUTE] FAIL dsp_out not ~zero: %0d %0d",
                     $signed(dol), $signed(dor));
        end
        // resume source
        bck_en = 1;
        fork
            begin
                for (int f = 0; f < 30; f++)
                    send_frame(24'h400000, -24'h400000);
            end
        join_none
        wait (!dmute);
        $display("[MUTE] unmuted after source resumed");
        if (errors == 0) $display("[MUTE] PASS: clock-loss mute/unmute");
        else $fatal(1, "[MUTE] FAIL");
        $finish;
    end
    initial begin
        #50000000;
        $fatal(1, "[MUTE] timeout mute=%b", dmute);
    end
endmodule
