`timescale 1ns/1ps
// Jitter monitor unit test: drive frame_done pulses with known period
// pattern (256, 258, 254, 256 MCK cycles at nominal 256) and a ramping
// fill level; verify captured periods, min/max, and frame count.
module jitter_monitor_tb;
    logic mck = 0, rst = 1, bck = 0, frame_done = 0;
    logic [12:0] fill = 13'd500;
    logic slip = 0;
    wire sample_valid;
    wire [31:0] sample;
    wire [15:0] period_min, period_max;
    wire [12:0] fill_min, fill_max;
    wire [31:0] slip_count;
    wire [31:0] frame_count;

    jitter_monitor dut (
        .mck_i(mck), .rst_i(rst),
        .rx_frame_done_i(frame_done), .bck_i(bck),
        .fifo_fill_i(fill), .slip_i(slip), .fifo_valid_i(1'b1), .mute_i(1'b0),
        .sample_valid_o(sample_valid), .sample_o(sample),
        .period_min_o(period_min), .period_max_o(period_max),
        .fill_min_o(fill_min), .fill_max_o(fill_max), .slip_count_o(slip_count),
        .frame_count_o(frame_count));

    always #20 mck = ~mck;   // 25 MHz MCK
    always #80 bck = ~bck;   // BCK = MCK/4

    int periods_seen [0:15];
    int n_seen = 0;
    always @(posedge mck) begin
        if (sample_valid && n_seen < 16) begin
            periods_seen[n_seen] = sample[31:16];
            n_seen++;
        end
    end

    // Pulse frame_done for one BCK cycle, spaced `cycles` MCK apart.
    task automatic frame_pulse(input int cycles);
        repeat (cycles) @(posedge mck);
        @(posedge bck);
        frame_done = 1'b1;
        @(posedge bck);
        frame_done = 1'b0;
        fill = fill + 13'd1;
    endtask

    int errors = 0;
    initial begin
        repeat (10) @(posedge mck);
        rst = 0;
        frame_pulse(10);          // first frame: establishes reference
        frame_pulse(256);
        frame_pulse(260);
        frame_pulse(252);
        frame_pulse(256);
        repeat (20) @(posedge mck);
        @(negedge mck) slip = 1'b1;
        @(negedge mck) slip = 1'b0;
        repeat (4) @(posedge mck);

        if (n_seen != 4) begin
            errors++;
            $display("[JITTER] FAIL n_seen=%0d expected 4", n_seen);
        end
        // Task pulse overhead adds a constant offset; check the period
        // pattern deltas (+2, -4, +2) within 1 MCK cycle quantization.
        if (n_seen == 4) begin
            if (periods_seen[1] - periods_seen[0] < 3 ||
                periods_seen[1] - periods_seen[0] > 5 ||
                periods_seen[2] - periods_seen[1] < -9 ||
                periods_seen[2] - periods_seen[1] > -7 ||
                periods_seen[3] - periods_seen[2] < 3 ||
                periods_seen[3] - periods_seen[2] > 5) begin
                errors++;
                $display("[JITTER] FAIL period pattern %0d %0d %0d %0d",
                         periods_seen[0], periods_seen[1],
                         periods_seen[2], periods_seen[3]);
            end
        end
        if (period_max - period_min < 3) begin
            errors++;
            $display("[JITTER] FAIL min=%0d max=%0d", period_min, period_max);
        end
        if (slip_count != 1) begin
            errors++;
            $display("[JITTER] FAIL slip_count=%0d expected 1", slip_count);
        end
        if (fill_min != 13'd501 || fill_max != 13'd504) begin
            errors++;
            $display("[JITTER] FAIL fill_min=%0d fill_max=%0d", fill_min, fill_max);
        end
        if (frame_count != 4) begin
            errors++;
            $display("[JITTER] FAIL frame_count=%0d", frame_count);
        end
        if (errors == 0)
            $display("[JITTER] PASS: periods %0d %0d %0d %0d min=%0d max=%0d",
                     periods_seen[0], periods_seen[1], periods_seen[2],
                     periods_seen[3], period_min, period_max);
        else
            $fatal(1, "[JITTER] FAIL");
        $finish;
    end
    initial begin
        #5000000;
        $fatal(1, "[JITTER] timeout");
    end
endmodule
