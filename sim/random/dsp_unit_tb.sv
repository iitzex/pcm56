`timescale 1ns/1ps
// audio_dsp unit dump: compensation with non-zero gain (top-level presets
// cannot set gain), comp+glitch enabled. Stimulus: deterministic LFSR-ish
// sequence generated in TB, mirrored by verify_dsp_unit.py seed logic:
// xorshift32, sample = state[31:8] sign-extended, plus sine-ish ramp mix.
module dsp_unit_tb;
    logic clk = 0, rst = 1, upd = 0;
    logic [23:0] lin = 0, rin = 0;
    wire [15:0] lout, rout;
    always #20 clk = ~clk;

    audio_dsp dut (
        .clk_i(clk), .rst_i(rst), .dsp_update_i(upd),
        .left_data_i(lin), .right_data_i(rin),
        .comp_en_i(1'b1), .glitch_en_i(1'b1),
        .off_l_i(16'sd300), .off_r_i(-16'sd200),
        .gain_pos_l_i(16'sd5000), .gain_neg_l_i(-16'sd3000),
        .gain_pos_r_i(-16'sd4000), .gain_neg_r_i(16'sd6000),
        .glitch_l_i(16'sd150), .glitch_r_i(-16'sd100),
        .dither_scale_i(9'd256), .ns_coeff_i(9'd256), .ns2_en_i(1'b1),
        .left_data_o(lout), .right_data_o(rout));

    logic [31:0] s = 32'h12345678;
    function automatic logic [31:0] xorshift(input logic [31:0] v);
        v = v ^ (v << 13); v = v ^ (v >> 17); v = v ^ (v << 5);
        return v;
    endfunction

    int fd, cycle = 0;
    always @(posedge clk) cycle <= cycle + 1;
    string outdir;
    initial begin
        if (!$value$plusargs("outdir=%s", outdir)) outdir = ".";
        fd = $fopen({outdir, "/dsp_unit.txt"}, "w");
        repeat (4) @(posedge clk);
        rst = 0;
        for (int i = 0; i < 600; i++) begin
            s = xorshift(s);
            // mix full-range random with small-signal segments
            if (i % 100 < 30) begin
                lin = {{16{s[31]}}, s[15:8]};
                rin = {{16{s[30]}}, s[23:16]};
            end else begin
                lin = s[31:8];
                rin = {s[7:0], s[31:16]};
            end
            // dsp_update every 16 MCK (OS2-like spacing)
            repeat (15) @(posedge clk);
            // dump pre-update state + xc, then pulse update
            $fwrite(fd, "%0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d\n",
                    i, cycle, $signed(lin), $signed(rin),
                    $signed(dut.xc_l), $signed(dut.xc_r),
                    $signed(dut.dither_l_ext), $signed(dut.dither_r_ext),
                    $signed(dut.err_l), $signed(dut.err_r),
                    dut.lfsr_l1, dut.lfsr_l2, dut.lfsr_r1, dut.lfsr_r2,
                    $signed(dut.err2_l), $signed(dut.err2_r));
            upd = 1;
            @(posedge clk);
            upd = 0;
            #1 $fwrite(fd, "out %0d %0d %0d\n", i, $signed(lout), $signed(rout));
        end
        $fclose(fd);
        $finish;
    end
endmodule
