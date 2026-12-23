`timescale 1ns/1ps
// Unit tests for software-only improvement modules:
// calib_regs, dc_block, slip_xfade, oversampler2_fir, audio_dsp comp.
// Self-checking; prints PASS/FAIL lines. Run: make sim_sw
module software_only_tb;
    logic clk = 1'b0;
    always #5 clk = ~clk;
    logic rst = 1'b1;
    int errors = 0;

    task automatic check(input bit cond, input string name);
        if (!cond) begin
            errors++;
            $display("[SW] FAIL: %s", name);
        end
    endtask

    // ------------------------------------------------------------ calib_regs
    logic        cal_we = 1'b0;
    logic [3:0]  cal_addr = '0, cal_rd = '0;
    logic [23:0] cal_data = '0;
    logic [31:0] cal_rdata;
    logic cal_comp_en, cal_glitch_en, cal_xfade_en, cal_dc_en;
    logic signed [15:0] cal_off_l, cal_off_r, cal_gpl, cal_gnl, cal_gpr, cal_gnr;
    logic signed [15:0] cal_gl_l, cal_gl_r;
    logic [8:0] cal_dscale, cal_ns;
    logic [2:0] cal_xlog2;
    logic [4:0] cal_dcshift;

    calib_regs calib_dut (
        .clk_i(clk), .rst_i(rst), .we_i(cal_we), .addr_i(cal_addr),
        .data_i(cal_data), .rd_addr_i(cal_rd), .rdata_o(cal_rdata),
        .comp_en_o(cal_comp_en), .glitch_en_o(cal_glitch_en),
        .xfade_en_o(cal_xfade_en), .dc_en_o(cal_dc_en),
        .off_l_o(cal_off_l), .off_r_o(cal_off_r),
        .gain_pos_l_o(cal_gpl), .gain_neg_l_o(cal_gnl),
        .gain_pos_r_o(cal_gpr), .gain_neg_r_o(cal_gnr),
        .glitch_l_o(cal_gl_l), .glitch_r_o(cal_gl_r),
        .dither_scale_o(cal_dscale), .ns_coeff_o(cal_ns), .ns2_en_o(),
        .xfade_log2_o(cal_xlog2), .dc_shift_o(cal_dcshift)
    );

    task automatic cal_write(input [3:0] a, input [23:0] d);
        @(negedge clk); cal_addr = a; cal_data = d; cal_we = 1'b1;
        @(negedge clk); cal_we = 1'b0;
    endtask

    // ------------------------------------------------------------ dc_block
    logic        dc_update = 1'b0, dc_en = 1'b0;
    logic [23:0] dc_in_l = '0, dc_in_r = '0, dc_out_l, dc_out_r;
    dc_block dc_dut (
        .clk_i(clk), .rst_i(rst), .update_i(dc_update), .en_i(dc_en),
        .shift_i(5'd4), .left_data_i(dc_in_l), .right_data_i(dc_in_r),
        .left_data_o(dc_out_l), .right_data_o(dc_out_r)
    );

    // ------------------------------------------------------------ slip_xfade
    logic        xf_update = 1'b0, xf_slip = 1'b0, xf_en = 1'b0;
    logic [23:0] xf_in_l = '0, xf_in_r = '0, xf_out_l, xf_out_r;
    slip_xfade xf_dut (
        .clk_i(clk), .rst_i(rst), .update_i(xf_update), .slip_i(xf_slip),
        .en_i(xf_en), .log2_len_i(3'd4),
        .left_data_i(xf_in_l), .right_data_i(xf_in_r),
        .left_data_o(xf_out_l), .right_data_o(xf_out_r)
    );

    // ------------------------------------------------------------ fir2
    logic        f2_trig = 1'b0;
    logic [23:0] f2_in_l = '0, f2_in_r = '0, f2_out_l, f2_out_r;
    oversampler2_fir f2_dut (
        .clk_i(clk), .rst_i(rst), .trigger_i(f2_trig),
        .left_data_i(f2_in_l), .right_data_i(f2_in_r),
        .left_data_o(f2_out_l), .right_data_o(f2_out_r)
    );

    // ------------------------------------------------------------ audio_dsp
    logic        dsp_update = 1'b0;
    logic [23:0] dsp_in_l = '0, dsp_in_r = '0;
    logic [15:0] dsp_out_l, dsp_out_r;
    logic        dsp_comp_en = 1'b0, dsp_glitch_en = 1'b0;
    logic signed [15:0] dsp_off = '0, dsp_glitch = '0;
    audio_dsp dsp_dut (
        .clk_i(clk), .rst_i(rst), .dsp_update_i(dsp_update),
        .left_data_i(dsp_in_l), .right_data_i(dsp_in_r),
        .comp_en_i(dsp_comp_en), .glitch_en_i(dsp_glitch_en),
        .off_l_i(dsp_off), .off_r_i(dsp_off),
        .gain_pos_l_i(16'sd0), .gain_neg_l_i(16'sd0),
        .gain_pos_r_i(16'sd0), .gain_neg_r_i(16'sd0),
        .glitch_l_i(dsp_glitch), .glitch_r_i(dsp_glitch),
        .dither_scale_i(9'd0),          // dither off: deterministic checks
        .ns_coeff_i(9'd0),              // NS off: no error feedback
        .ns2_en_i(1'b0),
        .left_data_o(dsp_out_l), .right_data_o(dsp_out_r)
    );

    task automatic dsp_push(input [23:0] v);
        @(negedge clk); dsp_in_l = v; dsp_in_r = v; dsp_update = 1'b1;
        @(negedge clk); dsp_update = 1'b0;
    endtask

    int i;
    logic [23:0] f2_phase1, f2_phase0;
    initial begin
        repeat (4) @(negedge clk);
        rst = 1'b0;
        @(negedge clk);

        // calib defaults neutral
        check(!cal_comp_en && !cal_glitch_en && !cal_xfade_en && !cal_dc_en,
              "calib ctrl default 0");
        check(cal_off_l == 0 && cal_dscale == 256 && cal_ns == 256,
              "calib defaults neutral");
        cal_rd = 4'd9; #1;
        check(cal_rdata == {8'hC5, 6'd0, 9'd256, 9'd256}, "calib readback dither/ns");
        cal_write(4'd1, 24'h000100);            // OFF_L = +1.0 LSB16
        cal_write(4'd0, 24'd1);                 // comp_en
        check(cal_off_l == 16'sd256 && cal_comp_en, "calib write off/ctrl");
        cal_rd = 4'd1; #1;
        check(cal_rdata[23:0] == 24'd256, "calib readback off");

        // dc_block bypass exact, then convergence (shift=4, fast)
        dc_in_l = 24'h123456; dc_in_r = 24'hEDCBA9; #1;
        check(dc_out_l == 24'h123456 && dc_out_r == 24'hEDCBA9, "dc bypass exact");
        dc_en = 1'b1;
        dc_in_l = 24'd1000000; dc_in_r = -24'sd500000;
        for (i = 0; i < 400; i++) begin
            @(negedge clk); dc_update = 1'b1;
            @(negedge clk); dc_update = 1'b0;
        end
        #1;
        check($signed(dc_out_l) < 1000 && $signed(dc_out_l) > -1000,
              "dc converges L");
        check($signed(dc_out_r) < 1000 && $signed(dc_out_r) > -1000,
              "dc converges R");
        // Full-scale opposite-polarity step: estimator near +FS (L) /
        // -FS (R), input jumps to the other extreme. x-dc_est exceeds
        // signed 32 bits; output must saturate, not wrap sign.
        dc_in_l = 24'h7FFFFF; dc_in_r = 24'h800000;
        for (i = 0; i < 400; i++) begin
            @(negedge clk); dc_update = 1'b1;
            @(negedge clk); dc_update = 1'b0;
        end
        dc_in_l = 24'h800000; dc_in_r = 24'h7FFFFF; #1;
        check(dc_out_l == 24'h800000, "dc FS step saturates L (no wrap)");
        check(dc_out_r == 24'h7FFFFF, "dc FS step saturates R (no wrap)");

        // slip_xfade bypass exact (2-stage pipeline: output lands two
        // posedges after the update negedge)
        xf_in_l = 24'h0ABCDE; xf_update = 1'b1;
        @(negedge clk); xf_update = 1'b0;
        @(posedge clk); #1;
        check(xf_out_l == 24'h0ABCDE, "xfade bypass exact");
        // Ramp input slope +1000/frame, slip to offset stream (+16000 jump):
        // fade length 16, first faded sample must be near extrapolation,
        // last must equal input exactly.
        xf_en = 1'b1;
        for (i = 0; i < 8; i++) begin
            @(negedge clk);
            xf_in_l = i * 1000; xf_in_r = i * 1000; xf_slip = 1'b0;
            xf_update = 1'b1;
            @(negedge clk); xf_update = 1'b0;
        end
        // slipped frame: input jumps by +16000 relative to trajectory
        @(negedge clk);
        xf_in_l = 8*1000 + 16000; xf_in_r = xf_in_l; xf_slip = 1'b1;
        xf_update = 1'b1;
        @(negedge clk); xf_update = 1'b0; xf_slip = 1'b0;
        @(posedge clk); #1;
        // old extrapolation = 7000+1000=8000; blend k=1/16: 8000+1000=9000
        check($signed(xf_out_l) == 9000, "xfade k=1 blend");
        for (i = 9; i <= 24; i++) begin
            @(negedge clk);
            xf_in_l = i*1000 + 16000; xf_in_r = xf_in_l;
            xf_update = 1'b1;
            @(negedge clk); xf_update = 1'b0;
            if (i == 23) begin
                @(posedge clk); #1;
                check(xf_out_l == xf_in_l, "xfade lands on input at k=len");
            end
        end

        // fir2: DC input 1.0 (24-bit 0x400000 = 0.5 FS) -> phase0/1 -> same
        f2_in_l = 24'h400000; f2_in_r = 24'h400000;
        for (i = 0; i < 20; i++) begin
            @(negedge clk); f2_trig = 1'b1;
            @(negedge clk); f2_trig = 1'b0;
            #1; f2_phase1 = f2_out_l;
            repeat (16) @(negedge clk);
            f2_phase0 = f2_out_l;
        end
        check(f2_phase1 == 24'h400000, "fir2 phase1 DC");
        check($signed(f2_phase0) > 24'sh3FF000 &&
              $signed(f2_phase0) < 24'sh401000, "fir2 phase0 DC gain ~1");

        // audio_dsp compensation: dither/NS off, truncating quantizer.
        // Input +40.0 LSB16 (10240 units, above magnitude-gate ramp),
        // off=+1.0 LSB16 -> 39.0 -> code 39.
        dsp_comp_en = 1'b1; dsp_off = 16'sd256;
        dsp_push(24'd10240);
        check($signed(dsp_out_l) == 39, "dsp sign-offset positive");
        dsp_push(-24'sd10240);
        check($signed(dsp_out_l) == -39, "dsp sign-offset negative");
        // comp off -> exact 40
        dsp_comp_en = 1'b0;
        dsp_push(24'd10240);
        check($signed(dsp_out_l) == 40, "dsp comp bypass");
        // magnitude gate: tiny input 1 LSB16, off=1 LSB16 must not
        // produce a full-LSB square-wave offset (code stays 0/1 range)
        dsp_comp_en = 1'b1;
        dsp_push(24'd256);
        check($signed(dsp_out_l) == 0, "dsp sign-offset gated at low level");
        // glitch pulse: crossing sample gets -glitch (upward crossing)
        dsp_comp_en = 1'b0;
        dsp_glitch_en = 1'b1; dsp_glitch = 16'sd512; // 2.0 LSB16
        dsp_push(-24'sd2560);   // establish negative sign (no crossing comp
                                // on this one if prev was positive it crosses;
                                // push twice to settle sign)
        dsp_push(-24'sd2560);
        dsp_push(24'd2560);     // upward crossing: 10 - 2 = 8
        check($signed(dsp_out_l) == 8, "dsp glitch crossing pulse");
        dsp_push(24'd2560);     // no crossing: back to 10
        check($signed(dsp_out_l) == 10, "dsp glitch only on crossing");

        if (errors == 0)
            $display("[SW] PASS: software-only modules");
        else
            $display("[SW] FAIL: %0d errors", errors);
        $finish;
    end
endmodule
