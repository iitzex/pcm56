`timescale 1ns/1ps
// Golden-model testbench for oversampler_fir.
// Vectors (stimulus + exact expected phase0/phase1 outputs) come from
// sim/gen_fir_vectors.py, which parses the coefficients from the RTL and
// models the MAC/saturation in exact integer arithmetic.
//
// Drive discipline mimics i2s_top: clk is MCK, bit_cnt advances every
// MCK_PER_BCK cycles, frame_done is held during bit_cnt 0 (FIR edge-detects
// it). Two passes: 256Fs (4 MCK/BCK) and 128Fs (2 MCK/BCK, tightest MAC
// budget: phase 0 must finish within the 66 MCK cycles to dsp bit_cnt 33).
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

    task automatic run_pass(input int cpb, input int check_from);
        // check_from: BRAM history is not cleared by reset (initial/GSR
        // only), so the second pass skips checks during the 70 zero-flush
        // frames at the head of the vector file.
        // Reset between passes so history starts zeroed like the vectors.
        @(negedge clk) rst = 1'b1;
        bit_cnt = 6'd63;
        frame_done = 1'b0;
        repeat (2) @(posedge clk);
        @(negedge clk) rst = 1'b0;
        for (int i = 0; i < n_frames; i++) begin
            left_in  = vec[1 + i*6 + 0];
            right_in = vec[1 + i*6 + 1];
            for (int c = 0; c < cpb; c++) cycle(6'd0, 1'b1);   // frame arrival
            for (int b = 1; b <= 31; b++)
                for (int c = 0; c < cpb; c++) cycle(b[5:0], 1'b0);
            for (int c = 0; c < cpb; c++) cycle(6'd32, 1'b0);
            if (i >= check_from)
                check("phase0", i, left_out, vec[1 + i*6 + 2],
                                   right_out, vec[1 + i*6 + 3]);
            for (int b = 33; b <= 63; b++)
                for (int c = 0; c < cpb; c++) cycle(b[5:0], 1'b0);
            cycle(6'd0, 1'b0);                     // phase1 -> output
            if (i >= check_from)
                check("phase1", i, left_out, vec[1 + i*6 + 4],
                                   right_out, vec[1 + i*6 + 5]);
        end
    endtask

    initial begin
        $readmemh("build/fir_vectors.hex", vec);
        n_frames = vec[0];
        if (n_frames <= 0 || n_frames > MAX_FRAMES)
            $fatal(1, "[FIR] bad vector count %0d", n_frames);

        run_pass(4, 0);    // 256Fs
        run_pass(2, 70);   // 128Fs, after zero-flush

        if (errors != 0)
            $fatal(1, "[FIR] FAIL: %0d/%0d checks mismatched", errors, checks);
        $display("[FIR] PASS: %0d frames x2 clock ratios, %0d phase checks, exact match",
                 n_frames, checks);
        $finish;
    end

    initial begin
        #10000000;
        $fatal(1, "[FIR] timeout");
    end
endmodule
