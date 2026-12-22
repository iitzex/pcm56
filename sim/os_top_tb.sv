`timescale 1ns/1ps
// Top-level 2x oversampling test: sequence stimulus in via I2S, PCM56 serial
// output decoded back to 16-bit samples (build/os_decoded.txt) for exact
// comparison against the FIR golden model by sim/check_os_output.py.
//
// The FIR MAC bursts at MCK rate after frame arrival (see oversampler_fir).
// synthesized DCCA clock (one edge per BCK step); this TB relies on it, so it
// also regression-tests that model against the golden sequence.
module os_top_tb;

    logic mck = 1'b0;
    logic rst_n = 1'b0;
    logic bck = 1'b0;
    logic lrck = 1'b1;
    logic data = 1'b0;
    wire bck2, le2, sdo2, bck3, le3, sdo3;

    i2s_top #(.FORMAT_I2S(1), .ENABLE_FIFO(1), .ENABLE_OS(1), .FIFO_PREFILL(0), .SLIP_XFADE_LOG2(0)) dut (
        .mck_i(mck), .rst_ni(rst_n),
        .lrck_i(lrck), .bck_i(bck), .data_i(data),
        .bck2_o(bck2), .le2_o(le2), .sdo2_o(sdo2),
        .bck3_o(bck3), .le3_o(le3), .sdo3_o(sdo3)
    );

    always #20 mck = ~mck;    // 25 MHz, 256Fs
    always #80 bck = ~bck;    // nominal input BCK, 64Fs

    // ---- stimulus -----------------------------------------------------------
    localparam int MAX_FRAMES = 4096;
    logic [23:0] stim [0:MAX_FRAMES*2];
    int n_frames;
    int tx_idx = 0;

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
        $readmemh("build/os_stimulus.hex", stim);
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
            send_slot(1'b0, lword);
            send_slot(1'b1, rword);
            tx_idx++;
        end
    end

    // ---- PCM56 serial decoder ----------------------------------------------
    int fd;
    int decoded = 0;
    logic [15:0] shift_l = '0, shift_r = '0;

    always @(posedge bck2) shift_l <= {shift_l[14:0], sdo2};
    always @(posedge bck3) shift_r <= {shift_r[14:0], sdo3};

    always @(negedge le2) begin
        if (rst_n && fd != 0) begin
            #1;
            $fwrite(fd, "%0d %0d\n", $signed(shift_l), $signed(shift_r));
            decoded++;
        end
    end

`ifdef OS_DEBUG
    int dbg_frames = 0;
    always @(posedge mck) begin
        if (rst_n && dut.clean_frame_done && dbg_frames < 30) begin
            dbg_frames++;
            $display("[DBG] f=%0d fill=%0d dout=%h stage_in=%h os=%h dsp=%h hist0=%h phase=%0d fd_fir=%b valid=%b",
                     dbg_frames,
                     (dut.jitter_fifo.wr_ptr - dut.jitter_fifo.rd_ptr) & 11'h7FF,
                     dut.fifo_dout, dut.stage_left_in, dut.os_left_data,
                     dut.dsp_left_data, dut.oversampler_inst.history_l[0],
                     dut.oversampler_inst.phase, dut.stage_frame_done_fir,
                     dut.fifo_output_valid);
        end
    end
`endif

    initial begin
        fd = $fopen("build/os_decoded.txt", "w");
        if (fd == 0) $fatal(1, "[OS] cannot open build/os_decoded.txt");
        // Assert reset as an edge: several blocks (FIR history, DSP error
        // feedback) rely on the async reset assertion; without it, simulation
        // X in the FIR history poisons the DSP error state permanently.
        // (On ECP5 hardware, GSR initializes these registers at power-up.)
        // rst_mck starts asserted (initial value), so first release reset and
        // let POR deassert it, then assert again to produce the async edge.
        rst_n = 1'b0;
        repeat (20) @(posedge mck);
        rst_n = 1'b1;
        repeat (20) @(posedge mck);
        rst_n = 1'b0;
        repeat (10) @(posedge mck);
        rst_n = 1'b1;
        // Run until stimulus plus pipeline flush has been transmitted:
        // 2 decoded samples per input frame.
        wait (tx_idx > n_frames + 30);
        repeat (40) @(posedge dut.clean_frame_done);
        $fclose(fd);
        $display("[OS] decoded %0d samples from %0d stimulus frames",
                 decoded, n_frames);
        if (decoded < 2 * n_frames)
            $fatal(1, "[OS] too few decoded samples: %0d", decoded);
        $finish;
    end

    initial begin
        #100000000;
        $fatal(1, "[OS] timeout (tx_idx=%0d decoded=%0d)", tx_idx, decoded);
    end
endmodule
