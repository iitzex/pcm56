`timescale 1ns/1ps
// End-to-end INL compensation load path: ER2 image -> jtagg_calib_loader
// -> calib_regs -> audio_dsp compensate(). The loader unit TB and the
// dsp_unit softmodel check cover the two ends separately; this closes
// the middle: nonzero off/gain/glitch written over ER2 must land in the
// register file (readback magic + payload) and change the DSP output
// versus the neutral-coefficient baseline, with no other change.
module calib_chain_tb;
    logic clk = 1'b0;
    logic rst = 1'b1;
    logic tog = 1'b0;
    logic [6:0] wdata = 7'd0;
    logic we;
    logic [3:0] addr, last_addr;
    logic [23:0] data, last_data;
    logic [3:0] rd_addr = 4'd0;
    logic [31:0] rdata;
    int errors = 0;

    jtagg_calib_loader loader (
        .clk_i(clk), .rst_i(rst),
        .er2_wr_toggle_i(tog), .er2_wdata_i(wdata),
        .we_o(we), .addr_o(addr), .data_o(data),
        .last_addr_o(last_addr), .last_data_o(last_data));

    logic comp_en, glitch_en, xfade_en, dc_en, ns2_en;
    logic signed [15:0] off_l, off_r, gp_l, gn_l, gp_r, gn_r, gl_l, gl_r;
    logic [8:0] dither_scale, ns_coeff;
    logic [2:0] xfade_log2;
    logic [4:0] dc_shift;
    calib_regs regs (
        .clk_i(clk), .rst_i(rst), .we_i(we), .addr_i(addr), .data_i(data),
        .rd_addr_i(rd_addr), .rdata_o(rdata),
        .comp_en_o(comp_en), .glitch_en_o(glitch_en),
        .xfade_en_o(xfade_en), .dc_en_o(dc_en),
        .off_l_o(off_l), .off_r_o(off_r),
        .gain_pos_l_o(gp_l), .gain_neg_l_o(gn_l),
        .gain_pos_r_o(gp_r), .gain_neg_r_o(gn_r),
        .glitch_l_o(gl_l), .glitch_r_o(gl_r),
        .dither_scale_o(dither_scale), .ns_coeff_o(ns_coeff),
        .xfade_log2_o(xfade_log2), .dc_shift_o(dc_shift),
        .ns2_en_o(ns2_en));

    logic dsp_update = 1'b0;
    logic [23:0] din_l = 24'h100000, din_r = 24'hF00000;
    logic [15:0] dout_l, dout_r;
    audio_dsp dsp (
        .clk_i(clk), .rst_i(rst), .dsp_update_i(dsp_update),
        .left_data_i(din_l), .right_data_i(din_r),
        .comp_en_i(comp_en), .glitch_en_i(glitch_en),
        .off_l_i(off_l), .off_r_i(off_r),
        .gain_pos_l_i(gp_l), .gain_neg_l_i(gn_l),
        .gain_pos_r_i(gp_r), .gain_neg_r_i(gn_r),
        .glitch_l_i(gl_l), .glitch_r_i(gl_r),
        .dither_scale_i(dither_scale), .ns_coeff_i(ns_coeff),
        .ns2_en_i(ns2_en),
        .left_data_o(dout_l), .right_data_o(dout_r));

    always #5 clk = ~clk;

    task automatic er2_write(input [6:0] v);
        begin
            wdata = v; #1 tog = ~tog; #1;
            repeat (5) @(posedge clk); #1;
        end
    endtask
    task automatic write_img(input [3:0] a, input [23:0] d);
        logic [27:0] word;
        begin
            word = {a, d};
            er2_write(7'h60);
            for (int k = 0; k < 4; k++) er2_write(word[7*k +: 7]);
            repeat (2) @(posedge clk); #1;
        end
    endtask
    task automatic check(input bit cond, input [8*48-1:0] what);
        begin
            if (!cond) begin errors++; $display("FAIL %0s", what); end
            else $display("pass %0s", what);
        end
    endtask
    task automatic dsp_pulse(output logic [15:0] ol, output logic [15:0] orr);
        begin
            @(posedge clk); #1 dsp_update = 1'b1;
            @(posedge clk); #1 dsp_update = 1'b0;
            repeat (2) @(posedge clk); #1;
            ol = dout_l; orr = dout_r;
        end
    endtask

    logic [15:0] base_l, base_r, cal_l, cal_r;
    initial begin
        repeat (4) @(posedge clk); rst = 1'b0; repeat (2) @(posedge clk); #1;
        dsp_pulse(base_l, base_r);
        // Nonzero INL coefficients over the real ER2 load path.
        write_img(4'd1, 24'h001000);  // OFF_L  = +16.0 LSB16 Q8.8
        write_img(4'd2, 24'hFFF000);  // OFF_R  = -16.0
        write_img(4'd3, 24'h001388);  // GAIN_POS_L = +5000
        write_img(4'd4, 24'hFFF448);  // GAIN_NEG_L = -3000
        write_img(4'd5, 24'hFFF060);  // GAIN_POS_R = -4000
        write_img(4'd6, 24'h001770);  // GAIN_NEG_R = +6000
        write_img(4'd7, 24'h000800);  // GLITCH_L = +8.0
        write_img(4'd8, 24'hFFF800);  // GLITCH_R = -8.0
        write_img(4'd0, 24'h000003);  // CTRL comp_en + glitch_en
        check(off_l === 16'sd4096 && off_r === -16'sd4096, "off landed");
        check(gp_l === 16'sd5000 && gn_l === -16'sd3000 &&
              gp_r === -16'sd4000 && gn_r === 16'sd6000, "gain landed");
        check(gl_l === 16'sd2048 && gl_r === -16'sd2048, "glitch landed");
        check(comp_en === 1'b1 && glitch_en === 1'b1, "ctrl landed");
        rd_addr = 4'd3; #1;
        check(rdata === {8'hC5, 24'h001388}, "readback gain_pos_l");
        rd_addr = 4'd1; #1;
        check(rdata === {8'hC5, 24'h001000}, "readback off_l");
        dsp_pulse(cal_l, cal_r);
        check(cal_l !== base_l, "dsp output L changed by calib");
        check(cal_r !== base_r, "dsp output R changed by calib");
        if (errors == 0) $display("[CALIB_CHAIN] PASS: ER2->regs->dsp nonzero comp");
        else $display("[CALIB_CHAIN] FAIL: %0d errors", errors);
        $finish;
    end
endmodule
