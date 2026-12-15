`timescale 1ns/1ps
// Golden-model testbench for oversampler_fir.
// Vectors (stimulus + exact expected phase0/phase1 outputs) come from
// sim/gen_fir_vectors.py, which parses the coefficients from the RTL and
// models the MAC/saturation in exact integer arithmetic.
//
// Drive discipline mimics the synthesized gated fir_clk: one clk_en cycle per
// bit_cnt step, frame_done is a single-cycle pulse. (In i2s_top simulation
// fir_clk is tied to mck and frame_done_fir is held for 4 mck cycles, so the
// top-level TB does not exercise this module the way synthesis clocks it.)
module fir_golden_tb;

    logic        clk = 1'b0;
    logic        rst = 1'b1;
    logic        frame_done = 1'b0;
    logic [5:0]  bit_cnt = 6'd63;
    logic [23:0] left_in = '0, right_in = '0;
    wire  [23:0] left_out, right_out;

    oversampler_fir #(.WIDTH(24)) dut (
        .clk_i(clk), .rst_i(rst), .clk_en_i(1'b1),
        .frame_done_i(frame_done), .bit_cnt_i(bit_cnt),
        .left_data_i(left_in), .right_data_i(right_in),
        .left_data_o(left_out), .right_data_o(right_out)
    );

    always #5 clk = ~clk;

    localparam int MAX_FRAMES = 4096;
    logic [23:0] vec [0:MAX_FRAMES*6];
    int n_frames, checks = 0, errors = 0;

    task automatic check(input string what, input int frame,
                         input [23:0] actual_l, input [23:0] exp_l,
                         input [23:0] actual_r, input [23:0] exp_r);
        checks++;
        if (actual_l !== exp_l || actual_r !== exp_r) begin
            errors++;
            if (errors <= 20)
                $display("[FAIL] frame %0d %s: L=%h (exp %h) R=%h (exp %h)",
                         frame, what, actual_l, exp_l, actual_r, exp_r);
        end
    endtask

    // One clock cycle with the given bit_cnt / frame_done, inputs set on negedge.
    task automatic cycle(input [5:0] bc, input logic fd);
        @(negedge clk);
        bit_cnt = bc;
        frame_done = fd;
        @(posedge clk);
        #1;
    endtask

    initial begin
        $readmemh("build/fir_vectors.hex", vec);
        n_frames = vec[0];
        if (n_frames <= 0 || n_frames > MAX_FRAMES)
            $fatal(1, "[FIR] bad vector count %0d", n_frames);

        repeat (2) @(posedge clk);
        @(negedge clk) rst = 1'b0;

        for (int i = 0; i < n_frames; i++) begin
            left_in  = vec[1 + i*6 + 0];
            right_in = vec[1 + i*6 + 1];
            cycle(6'd63, 1'b1);                    // frame arrival: shift history
            for (int b = 1; b <= 26; b++)          // 24 MAC steps + BRAM pipe + latch
                cycle(b[5:0], 1'b0);
            cycle(6'd32, 1'b0);                    // phase0 -> output, start phase1
            check("phase0", i, left_out, vec[1 + i*6 + 2],
                               right_out, vec[1 + i*6 + 3]);
            for (int b = 33; b <= 34; b++)         // phase1 bypass latch
                cycle(b[5:0], 1'b0);
            cycle(6'd0, 1'b0);                     // phase1 -> output
            check("phase1", i, left_out, vec[1 + i*6 + 4],
                               right_out, vec[1 + i*6 + 5]);
        end

        if (errors != 0)
            $fatal(1, "[FIR] FAIL: %0d/%0d checks mismatched", errors, checks);
        $display("[FIR] PASS: %0d frames, %0d phase checks, exact match",
                 n_frames, checks);
        $finish;
    end

    initial begin
        #10000000;
        $fatal(1, "[FIR] timeout");
    end
endmodule
