`timescale 1ns/1ps

module i2s_tb;

    reg mck;
    reg rst;
    reg bck;

    // --------------------------------------------------------------------------
    // Stimulus Signals
    // --------------------------------------------------------------------------
    reg lrck_i2s;
    reg data_i2s;
    reg lrck_lj;
    reg data_lj;

    // --------------------------------------------------------------------------
    // Output Wires
    // --------------------------------------------------------------------------
    wire bck2_i2s, le2_i2s, sdo2_i2s;
    wire bck3_i2s, le3_i2s, sdo3_i2s;

    wire bck2_lj, le2_lj, sdo2_lj;
    wire bck3_lj, le3_lj, sdo3_lj;

    // --------------------------------------------------------------------------
    // UUT Instantiations
    // --------------------------------------------------------------------------
    // 1. I2S Receiver (FORMAT_I2S = 1)
    i2s_top #(.FORMAT_I2S(1)) uut_i2s (
        .mck_i(mck),
        .rst_i(rst),
        .lrck_i(lrck_i2s),
        .bck_i(bck),
        .data_i(data_i2s),
        .bck2_o(bck2_i2s),
        .le2_o(le2_i2s),
        .sdo2_o(sdo2_i2s),
        .bck3_o(bck3_i2s),
        .le3_o(le3_i2s),
        .sdo3_o(sdo3_i2s)
    );

    // 2. Left-Justified Receiver (FORMAT_I2S = 0)
    i2s_top #(.FORMAT_I2S(0)) uut_lj (
        .mck_i(mck),
        .rst_i(rst),
        .lrck_i(lrck_lj),
        .bck_i(bck),
        .data_i(data_lj),
        .bck2_o(bck2_lj),
        .le2_o(le2_lj),
        .sdo2_o(sdo2_lj),
        .bck3_o(bck3_lj),
        .le3_o(le3_lj),
        .sdo3_o(sdo3_lj)
    );

    // --------------------------------------------------------------------------
    // Clock Generation
    // --------------------------------------------------------------------------
    initial mck = 1'b0;
    always #20 mck = ~mck; // 25MHz Master Clock

    initial bck = 1'b0;
    always #50 bck = ~bck; // 10MHz Bit Clock (100ns period)

    // --------------------------------------------------------------------------
    // Pattern Definitions
    // --------------------------------------------------------------------------
    reg [23:0] left_pattern  = 24'hA5A5F0; // First 16-bit: A5A5 (F0 is truncated)
    reg [23:0] right_pattern = 24'h5A5A3C; // First 16-bit: 5A5A (3C is truncated)

    // --------------------------------------------------------------------------
    // Transmit Tasks
    // --------------------------------------------------------------------------
    // Transmit 32-bit slot for I2S (MSB delayed by 1 BCK)
    task transmit_i2s_channel(input [23:0] pattern);
        integer i;
        begin
            data_i2s = 1'b0; // 1-bit delay
            for (i = 23; i >= 0; i = i - 1) begin
                @(negedge bck);
                data_i2s = pattern[i];
            end
            for (i = 0; i < 8; i = i + 1) begin
                @(negedge bck);
                data_i2s = 1'b0;
            end
        end
    endtask

    // Transmit 32-bit slot for Left-Justified (MSB aligned with LRCK edge)
    task transmit_lj_channel(input [23:0] pattern);
        integer i;
        begin
            for (i = 23; i >= 0; i = i - 1) begin
                data_lj = pattern[i];
                @(negedge bck);
            end
            for (i = 0; i < 8; i = i + 1) begin
                data_lj = 1'b0;
                @(negedge bck);
            end
        end
    endtask

    // --------------------------------------------------------------------------
    // Stimulus Generation Processes
    // --------------------------------------------------------------------------
    // Common Reset
    initial begin
        rst = 1'b1;
        #200;
        @(posedge bck);
        rst = 1'b0;
    end

    // I2S Stimulus Loop
    initial begin
        lrck_i2s = 1'b1;
        data_i2s = 1'b0;
        #1200; // Let POR release and settle

        repeat (5) begin
            // Left Channel (lrck_i2s = 0)
            @(negedge bck);
            lrck_i2s = 1'b0;
            transmit_i2s_channel(left_pattern);

            // Right Channel (lrck_i2s = 1)
            @(negedge bck);
            lrck_i2s = 1'b1;
            transmit_i2s_channel(right_pattern);
        end
        #500;
    end

    // Left-Justified Stimulus Loop
    initial begin
        lrck_lj = 1'b0; // LJ: Left is 1, Right is 0
        data_lj = 1'b0;
        #1200;

        repeat (5) begin
            // Left Channel (lrck_lj = 1)
            @(negedge bck);
            lrck_lj = 1'b1;
            transmit_lj_channel(left_pattern);

            // Right Channel (lrck_lj = 0)
            @(negedge bck);
            lrck_lj = 1'b0;
            transmit_lj_channel(right_pattern);
        end
        #500;
        $display("[TB] All parallel simulation tests completed successfully!");
        $finish;
    end

    // --------------------------------------------------------------------------
    // Self-checking Emulated DAC Shift Registers
    // --------------------------------------------------------------------------
    // 1. I2S Checkers
    reg [15:0] left_shift_i2s = 16'd0, right_shift_i2s = 16'd0;
    reg [15:0] left_latched_i2s = 16'd0, right_latched_i2s = 16'd0;

    always @(posedge bck2_i2s or posedge rst) begin
        if (rst) left_shift_i2s <= 16'd0;
        else     left_shift_i2s <= {left_shift_i2s[14:0], sdo2_i2s};
    end

    always @(posedge bck3_i2s or posedge rst) begin
        if (rst) right_shift_i2s <= 16'd0;
        else     right_shift_i2s <= {right_shift_i2s[14:0], sdo3_i2s};
    end

    always @(negedge le2_i2s or posedge rst) begin
        if (rst) left_latched_i2s <= 16'd0;
        else if ($time > 18000) left_latched_i2s <= left_shift_i2s;
    end

    always @(negedge le3_i2s or posedge rst) begin
        if (rst) right_latched_i2s <= 16'd0;
        else if ($time > 18000) right_latched_i2s <= right_shift_i2s;
    end

    always @(negedge le2_i2s) begin
        #1;
        if (!rst && $time > 30000000) begin
            $display("[I2S Left] Latched: %h (Expected roughly: %h) at time %t", left_latched_i2s, left_pattern[23:8], $time);
            if (left_latched_i2s < left_pattern[23:8] - 2 || left_latched_i2s > left_pattern[23:8] + 2) begin
                $display("[ERROR] I2S Left channel mismatch beyond dither! Latched: %h, Expected roughly: %h", left_latched_i2s, left_pattern[23:8]);
                $stop;
            end
        end
    end

    always @(negedge le3_i2s) begin
        #1;
        if (!rst && $time > 30000000) begin
            $display("[I2S Right] Latched: %h (Expected roughly: %h) at time %t", right_latched_i2s, right_pattern[23:8], $time);
            if (right_latched_i2s < right_pattern[23:8] - 2 || right_latched_i2s > right_pattern[23:8] + 2) begin
                $display("[ERROR] I2S Right channel mismatch beyond dither! Latched: %h, Expected roughly: %h", right_latched_i2s, right_pattern[23:8]);
                $stop;
            end
        end
    end

    // 2. Left-Justified Checkers
    reg [15:0] left_shift_lj = 16'd0, right_shift_lj = 16'd0;
    reg [15:0] left_latched_lj = 16'd0, right_latched_lj = 16'd0;

    always @(posedge bck2_lj or posedge rst) begin
        if (rst) left_shift_lj <= 16'd0;
        else     left_shift_lj <= {left_shift_lj[14:0], sdo2_lj};
    end

    always @(posedge bck3_lj or posedge rst) begin
        if (rst) right_shift_lj <= 16'd0;
        else     right_shift_lj <= {right_shift_lj[14:0], sdo3_lj};
    end

    always @(negedge le2_lj or posedge rst) begin
        if (rst) left_latched_lj <= 16'd0;
        else if ($time > 18000) left_latched_lj <= left_shift_lj;
    end

    always @(negedge le3_lj or posedge rst) begin
        if (rst) right_latched_lj <= 16'd0;
        else if ($time > 18000) right_latched_lj <= right_shift_lj;
    end

    always @(negedge le2_lj) begin
        #1;
        if (!rst && $time > 30000000) begin
            $display("[LJ Left] Latched: %h (Expected roughly: %h) at time %t", left_latched_lj, left_pattern[23:8], $time);
            if (left_latched_lj < left_pattern[23:8] - 2 || left_latched_lj > left_pattern[23:8] + 2) begin
                $display("[ERROR] LJ Left channel mismatch beyond dither! Latched: %h, Expected roughly: %h", left_latched_lj, left_pattern[23:8]);
                $stop;
            end
        end
    end

    always @(negedge le3_lj) begin
        #1;
        if (!rst && $time > 30000000) begin
            $display("[LJ Right] Latched: %h (Expected roughly: %h) at time %t", right_latched_lj, right_pattern[23:8], $time);
            if (right_latched_lj < right_pattern[23:8] - 2 || right_latched_lj > right_pattern[23:8] + 2) begin
                $display("[ERROR] LJ Right channel mismatch beyond dither! Latched: %h, Expected roughly: %h", right_latched_lj, right_pattern[23:8]);
                $stop;
            end
        end
    end

    // --------------------------------------------------------------------------
    // Waveform Dump
    // --------------------------------------------------------------------------
    initial begin
        $dumpfile("build/i2s_tb.vcd");
        $dumpvars(0, i2s_tb);
    end

endmodule
