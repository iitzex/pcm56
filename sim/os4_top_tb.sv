`timescale 1ns/1ps
// Top-level 4x oversampling test: same stimulus as sim/os_top_tb.sv,
// PCM56 serial output decoded back to 16-bit samples
// (build/os4_decoded.txt) for comparison against the stage1+stage2
// cascade golden model by sim/check_os4_output.py.
//
// Protocol checks (clean BCK period = 4 MCK = 160 ns here):
//   - four LE falls per input frame, latch spacing exactly 16 BCK
//   - LE high 15 BCK / low 1 BCK (second DUT with OS4_LE_LOW2: 14/2)
//   - LE falls 120 ns after a BCK rising edge (the LSB clock) and
//     40 ns before the next rising edge (the next MSB clock)
//   - dsp_update only at bit_cnt 1/17/33/49, four per frame
//   - le2==le3 and bck2==bck3 at all times after reset
// INVERSE_SINC=1 is set on the main DUT on purpose: OS4 uses the
// OS4-latch-rate pre-compensator set, and the checker golden applies
// the same 15-tap pre-compensation ahead of the cascade.
// Variants: -DOS4_TB_512 (MCK_PER_BCK=8, MCK doubled), -DOS4_TB_LJ
// (Left-Justified input). Decoded output file is the same, so
// sim/check_os4_output.py validates every variant.
module os4_top_tb;

`ifdef OS4_TB_LJ
    localparam int FORMAT_I2S = 0;
`else
    localparam int FORMAT_I2S = 1;
`endif
`ifdef OS4_TB_512
    localparam int MCK_PER_BCK = 8;
    localparam int MCK_HALF_NS = 10;
    localparam int LE_FALL_PHASE_NS = 100; // BCK negedge + 1 MCK ODDR
`else
    localparam int MCK_PER_BCK = 4;
    localparam int MCK_HALF_NS = 20;
    localparam int LE_FALL_PHASE_NS = 120;
`endif

    logic mck = 1'b0;
    logic rst_n = 1'b0;
    logic bck = 1'b0;
    logic lrck = 1'b1;
    logic data = 1'b0;
    wire bck2, le2, sdo2, bck3, le3, sdo3;
    wire bck2b, le2b, sdo2b, bck3b, le3b, sdo3b;

    i2s_top #(.FORMAT_I2S(FORMAT_I2S), .ENABLE_FIFO(1), .ENABLE_OS(1),
              .MCK_PER_BCK(MCK_PER_BCK),
              .OS_FACTOR(4), .INVERSE_SINC(1), .FIFO_PREFILL(0), .SLIP_XFADE_LOG2(0)) dut (
        .mck_i(mck), .rst_ni(rst_n),
        .lrck_i(lrck), .bck_i(bck), .data_i(data),
        .bck2_o(bck2), .le2_o(le2), .sdo2_o(sdo2),
        .bck3_o(bck3), .le3_o(le3), .sdo3_o(sdo3)
    );

    // LE low-2 A/B variant: protocol timing only, data not decoded.
    i2s_top #(.FORMAT_I2S(FORMAT_I2S), .ENABLE_FIFO(1), .ENABLE_OS(1),
              .MCK_PER_BCK(MCK_PER_BCK),
              .OS_FACTOR(4), .OS4_LE_LOW2(1), .FIFO_PREFILL(0), .SLIP_XFADE_LOG2(0)) dut_low2 (
        .mck_i(mck), .rst_ni(rst_n),
        .lrck_i(lrck), .bck_i(bck), .data_i(data),
        .bck2_o(bck2b), .le2_o(le2b), .sdo2_o(sdo2b),
        .bck3_o(bck3b), .le3_o(le3b), .sdo3_o(sdo3b)
    );

    always #(MCK_HALF_NS) mck = ~mck;  // 256Fs (512Fs variant: 2x)
    always #80 bck = ~bck;    // nominal input BCK, 64Fs

    localparam int BCK_NS = 160;

    // ---- stimulus -----------------------------------------------------------
    localparam int MAX_FRAMES = 4096;
    logic [23:0] stim [0:MAX_FRAMES*2];
    int n_frames;
    int tx_idx = 0;

    task automatic send_slot(input logic is_left, input [23:0] word);
        if (FORMAT_I2S) begin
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
        end else begin
            // LJ: LRCK high = left, MSB in first bit after LRCK edge.
            @(negedge bck);
            lrck = is_left ? 1'b1 : 1'b0;
            data = word[23];
            for (int i = 22; i >= 0; i--) begin
                @(negedge bck);
                data = word[i];
            end
            for (int i = 0; i < 8; i++) begin
                @(negedge bck);
                data = 1'b0;
            end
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
            send_slot(1'b1, lword);
            send_slot(1'b0, rword);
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

    // ---- protocol checks ----------------------------------------------------
    int proto_errors = 0;
    int le_falls = 0;
    time last_bck_pos = 0;
    time last_le_fall = 0, last_le_rise = 0;
    time last_le2b_fall = 0, last_le2b_rise = 0;
    int le2b_falls = 0;

    task automatic proto_fail(input string msg);
        proto_errors++;
        if (proto_errors <= 20)
            $display("[OS4] PROTOCOL FAIL t=%0t: %s", $time, msg);
    endtask

    always @(posedge bck2) last_bck_pos = $time;

    // Skip the first few LE pulses after reset (partial pulse / startup).
    always @(negedge le2) begin
        if (rst_n) begin
            le_falls++;
            if (le_falls > 4) begin
                if ($time - last_le_fall != 16 * BCK_NS)
                    proto_fail("LE latch spacing != 16 BCK");
                if ($time - last_le_rise != 15 * BCK_NS)
                    proto_fail("LE high != 15 BCK");
                // Fall after the LSB clock, before the next MSB clock:
                // negedge-CE update + 1 MCK ODDR delay = 120 ns after
                // the LSB rising edge, 40 ns before the MSB edge.
                if ($time - last_bck_pos != LE_FALL_PHASE_NS)
                    proto_fail("LE fall phase wrong after LSB clock");
            end
            last_le_fall = $time;
        end
    end

    always @(posedge le2) begin
        if (rst_n) begin
            if (le_falls > 4 && $time - last_le_fall != 1 * BCK_NS)
                proto_fail("LE low != 1 BCK");
            last_le_rise = $time;
        end
    end

    always @(negedge le2b) begin
        if (rst_n) begin
            le2b_falls++;
            if (le2b_falls > 4) begin
                if ($time - last_le2b_fall != 16 * BCK_NS)
                    proto_fail("LOW2 LE latch spacing != 16 BCK");
                if ($time - last_le2b_rise != 14 * BCK_NS)
                    proto_fail("LOW2 LE high != 14 BCK");
            end
            last_le2b_fall = $time;
        end
    end

    always @(posedge le2b) begin
        if (rst_n) begin
            if (le2b_falls > 4 && $time - last_le2b_fall != 2 * BCK_NS)
                proto_fail("LOW2 LE low != 2 BCK");
            last_le2b_rise = $time;
        end
    end

    // dsp_update phases + count per clean frame; channel lockstep.
    int dsp_per_frame = 0;
    logic frame_started = 1'b0;
    always @(posedge mck) begin
        if (rst_n) begin
            if (le2 !== le3)   proto_fail("le2 != le3");
            if (bck2 !== bck3) proto_fail("bck2 != bck3");
            if (dut.dsp_update) begin
                dsp_per_frame++;
                if (!(dut.stage_bit_cnt == 6'd1 ||
                      dut.stage_bit_cnt == 6'd17 ||
                      dut.stage_bit_cnt == 6'd33 ||
                      dut.stage_bit_cnt == 6'd49))
                    proto_fail("dsp_update at wrong bit_cnt");
            end
            if (dut.clean_frame_done) begin
                if (frame_started && dsp_per_frame != 4)
                    proto_fail("dsp_update count per frame != 4");
                frame_started = 1'b1;
                dsp_per_frame = 0;
            end
        end
    end

    initial begin
        fd = $fopen("build/os4_decoded.txt", "w");
        if (fd == 0) $fatal(1, "[OS4] cannot open build/os4_decoded.txt");
        // Assert reset as an edge (see os_top_tb for why).
        rst_n = 1'b0;
        repeat (20) @(posedge mck);
        rst_n = 1'b1;
        repeat (20) @(posedge mck);
        rst_n = 1'b0;
        repeat (10) @(posedge mck);
        rst_n = 1'b1;
        // Run until stimulus plus pipeline flush has been transmitted:
        // 4 decoded samples per input frame.
        wait (tx_idx > n_frames + 30);
        repeat (40) @(posedge dut.clean_frame_done);
        $fclose(fd);
        $display("[OS4] decoded %0d samples from %0d stimulus frames, %0d LE falls",
                 decoded, n_frames, le_falls);
        if (decoded < 4 * n_frames)
            $fatal(1, "[OS4] too few decoded samples: %0d", decoded);
        if (proto_errors != 0)
            $fatal(1, "[OS4] %0d protocol errors", proto_errors);
        $display("[OS4] PASS: protocol (4 windows, LE 15/1 and 14/2, dsp phases)");
        $finish;
    end

    initial begin
        #100000000;
        $fatal(1, "[OS4] timeout (tx_idx=%0d decoded=%0d)", tx_idx, decoded);
    end
endmodule
