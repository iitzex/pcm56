`timescale 1ns/1ps

// -----------------------------------------------------------------------------
// Simulation models for ECP5 primitives (DCCA, ODDRX1F, EHXPLLL)
// -----------------------------------------------------------------------------
module DCCA (
    input  logic CLKI,
    input  logic CE,
    output logic CLKO
);
    assign CLKO = CLKI;  // Behavioral: just pass through
endmodule

module ODDRX1F (
    input  logic D0,
    input  logic D1,
    input  logic SCLK,
    input  logic RST,
    output logic Q
);
    logic q_r;
    always_ff @(posedge SCLK or posedge RST) begin
        if (RST)
            q_r <= D0;
        else
            q_r <= q_r ? D1 : D0;
    end
    assign Q = q_r;
endmodule

module EHXPLLL #(
    parameter int CLKI_DIV = 1,
    parameter int CLKFB_DIV = 1,
    parameter int CLKOP_DIV = 1,
    parameter int CLKI_FREQ = 24,
    parameter int CLKOP_FREQ = 24,
    parameter string FEEDBK_PATH = "CLKOP",
    parameter int PLL_LOCK_MODE = 1,
    parameter int ICP_CURRENT = 3,
    parameter int LPF_RESISTOR = 4,
    parameter int LPF_CAPACITOR = 2
) (
    input  logic CLKI,
    input  logic RST,
    input  logic CLKFB,
    output logic CLKOP,
    output logic LOCK,
    output logic CLKOS,
    output logic CLKOS2,
    output logic CLKOS3
);
    // Behavioral model: pass through with lock delay
    logic locked;
    always_ff @(posedge CLKI or posedge RST) begin
        if (RST)
            locked <= 1'b0;
        else
            locked <= 1'b1;
    end
    assign CLKOP = CLKI;
    assign LOCK = locked;
    assign CLKOS = 1'b0;
    assign CLKOS2 = 1'b0;
    assign CLKOS3 = 1'b0;
endmodule

module i2s_tb;

    logic mck;
    logic rst_n;
    logic bck;

    // --------------------------------------------------------------------------
    // Stimulus Signals
    // --------------------------------------------------------------------------
    logic lrck_i2s;
    logic data_i2s;
    logic lrck_lj;
    logic data_lj;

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
    i2s_top #(.FORMAT_I2S(1), .FIFO_PREFILL(0), .SLIP_XFADE_LOG2(0)) uut_i2s (
        .mck_i(mck),
        .rst_ni(rst_n),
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
    i2s_top #(.FORMAT_I2S(0), .FIFO_PREFILL(0), .SLIP_XFADE_LOG2(0)) uut_lj (
        .mck_i(mck),
        .rst_ni(rst_n),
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
    always #80 bck = ~bck; // 64Fs BCK, MCK=256Fs (ratio 4)

    // --------------------------------------------------------------------------
    // Pattern Definitions
    // --------------------------------------------------------------------------
    localparam time CHECK_START_TIME = 800000; // after FIR history fills (64 frames + FIFO)
    localparam int DITHER_TOLERANCE = 128; // dither + FIR phase0 DC gain

    logic [23:0] left_pattern  = 24'hA5A5F0; // First 16-bit: A5A5 (F0 is truncated)
    logic [23:0] right_pattern = 24'h5A5A3C; // First 16-bit: 5A5A (3C is truncated)

    task automatic check_sample(
        input string name,
        input [15:0] actual,
        input [15:0] expected
    );
        int diff;
        begin
            diff = $signed(actual) - $signed(expected);
            if (diff < 0) diff = -diff;

            $display("[%s] Latched: %h (Expected roughly: %h) at time %t", name, actual, expected, $time);
            if (diff > DITHER_TOLERANCE) begin
                $fatal(1, "[ERROR] %s mismatch beyond dither! Latched: %h, Expected roughly: %h", name, actual, expected);
            end
        end
    endtask

    // --------------------------------------------------------------------------
    // Transmit Tasks
    // --------------------------------------------------------------------------
    // Transmit 32-bit slot for I2S (MSB delayed by 1 BCK)
    task automatic transmit_i2s_channel(input [23:0] pattern);
        int i;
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
    task automatic transmit_lj_channel(input [23:0] pattern);
        int i;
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
    // Common active-low reset
    initial begin
        rst_n = 1'b0;
        #200;
        @(posedge bck);
        rst_n = 1'b1;
    end

    // I2S Stimulus Loop
    initial begin
        lrck_i2s = 1'b1;
        data_i2s = 1'b0;
        #1200; // Let POR release and settle

        repeat (110) begin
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

        repeat (110) begin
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
    logic [15:0] left_shift_i2s = 16'd0, right_shift_i2s = 16'd0;
    logic [15:0] left_latched_i2s = 16'd0, right_latched_i2s = 16'd0;

    always_ff @(posedge bck2_i2s or negedge rst_n) begin
        if (!rst_n) left_shift_i2s <= 16'd0;
        else        left_shift_i2s <= {left_shift_i2s[14:0], sdo2_i2s};
    end

    always_ff @(posedge bck3_i2s or negedge rst_n) begin
        if (!rst_n) right_shift_i2s <= 16'd0;
        else        right_shift_i2s <= {right_shift_i2s[14:0], sdo3_i2s};
    end

    always_ff @(negedge le2_i2s or negedge rst_n) begin
        if (!rst_n) left_latched_i2s <= 16'd0;
        else if ($realtime > 18000) left_latched_i2s <= left_shift_i2s;
    end

    always_ff @(negedge le3_i2s or negedge rst_n) begin
        if (!rst_n) right_latched_i2s <= 16'd0;
        else if ($realtime > 18000) right_latched_i2s <= right_shift_i2s;
    end

    always @(negedge le2_i2s) begin
        #1;
        if (rst_n && $realtime > CHECK_START_TIME)
            check_sample("I2S Left", left_latched_i2s, left_pattern[23:8]);
    end

    always @(negedge le3_i2s) begin
        #1;
        if (rst_n && $realtime > CHECK_START_TIME)
            check_sample("I2S Right", right_latched_i2s, right_pattern[23:8]);
    end

    // 2. Left-Justified Checkers
    logic [15:0] left_shift_lj = 16'd0, right_shift_lj = 16'd0;
    logic [15:0] left_latched_lj = 16'd0, right_latched_lj = 16'd0;

    always_ff @(posedge bck2_lj or negedge rst_n) begin
        if (!rst_n) left_shift_lj <= 16'd0;
        else        left_shift_lj <= {left_shift_lj[14:0], sdo2_lj};
    end

    always_ff @(posedge bck3_lj or negedge rst_n) begin
        if (!rst_n) right_shift_lj <= 16'd0;
        else        right_shift_lj <= {right_shift_lj[14:0], sdo3_lj};
    end

    always_ff @(negedge le2_lj or negedge rst_n) begin
        if (!rst_n) left_latched_lj <= 16'd0;
        else if ($realtime > 18000) left_latched_lj <= left_shift_lj;
    end

    always_ff @(negedge le3_lj or negedge rst_n) begin
        if (!rst_n) right_latched_lj <= 16'd0;
        else if ($realtime > 18000) right_latched_lj <= right_shift_lj;
    end

    always @(negedge le2_lj) begin
        #1;
        if (rst_n && $realtime > CHECK_START_TIME)
            check_sample("LJ Left", left_latched_lj, left_pattern[23:8]);
    end

    always @(negedge le3_lj) begin
        #1;
        if (rst_n && $realtime > CHECK_START_TIME)
            check_sample("LJ Right", right_latched_lj, right_pattern[23:8]);
    end

    // --------------------------------------------------------------------------
    // Waveform Dump
    // --------------------------------------------------------------------------
    initial begin
        $dumpfile("build/i2s_tb.vcd");
        $dumpvars(0, i2s_tb);
    end

endmodule
