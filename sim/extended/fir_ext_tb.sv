`timescale 1ns/1ps
// Extended FIR TB: stream N frames from hex file, dump phase0/phase1 outputs.
// Drive discipline: frame_done pulse at bit_cnt 0, wait burst, sample phase0,
// then wrap bit_cnt 63->0 to latch phase1. -DEXT_IS for INVERSE_SINC=1.
module fir_ext_tb;
    logic clk = 1'b0;
    logic rst = 1'b1;
    logic frame_done = 1'b0;
    logic [5:0] bit_cnt = 6'd63;
    logic [23:0] left_in = '0, right_in = '0;
    wire [23:0] left_out, right_out;
`ifdef EXT_IS
    localparam int INVERSE_SINC = 1;
`else
    localparam int INVERSE_SINC = 0;
`endif
    oversampler_fir #(.WIDTH(24), .INVERSE_SINC(INVERSE_SINC)) dut (
        .clk_i(clk), .rst_i(rst), .clk_en_i(1'b1),
        .frame_done_i(frame_done), .bit_cnt_i(bit_cnt),
        .left_data_i(left_in), .right_data_i(right_in),
        .left_data_o(left_out), .right_data_o(right_out));
    always #5 clk = ~clk;

    localparam int MAX_FRAMES = 300000;
    logic [23:0] stim [0:MAX_FRAMES*2];
    int n_frames, x_errors = 0;
    string stim_path, out_path;
    int fd;

    initial begin
        if (!$value$plusargs("stim=%s", stim_path)) stim_path = "fir_stim.hex";
        if (!$value$plusargs("out=%s", out_path)) out_path = "fir_out.txt";
        $readmemh(stim_path, stim);
        n_frames = stim[0];
        fd = $fopen(out_path, "w");
        if (!fd) $fatal(1, "cannot open out");
        repeat (4) @(posedge clk);
        @(negedge clk) rst = 1'b0;
        for (int i = 0; i < n_frames; i++) begin
            @(negedge clk);
            left_in = stim[1 + i*2];
            right_in = stim[1 + i*2 + 1];
            bit_cnt = 6'd0;
            frame_done = 1'b1;
            @(posedge clk);
            @(negedge clk) frame_done = 1'b0;
            repeat (70) @(posedge clk);
            #1;
            if (^left_out === 1'bx || ^right_out === 1'bx) x_errors++;
            $fwrite(fd, "%0d %0d ", $signed(left_out), $signed(right_out));
            @(negedge clk) bit_cnt = 6'd63;
            @(posedge clk);
            @(negedge clk) bit_cnt = 6'd0;
            @(posedge clk);
            #1;
            if (^left_out === 1'bx || ^right_out === 1'bx) x_errors++;
            $fwrite(fd, "%0d %0d\n", $signed(left_out), $signed(right_out));
            @(negedge clk) bit_cnt = 6'd63;
        end
        $fclose(fd);
        if (x_errors != 0) $fatal(1, "[FIR-EXT] %0d X outputs", x_errors);
        $display("[FIR-EXT] PASS: %0d frames dumped, no X", n_frames);
        $finish;
    end
    initial begin
        #20000000000;
        $fatal(1, "[FIR-EXT] timeout");
    end
endmodule
