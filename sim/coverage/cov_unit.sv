`timescale 1ns/1ps
// Directed unit harness for Verilator coverage of the RTL modified for the
// OS4 HIL integration (coverage + bit-true checks):
//   rtl/oversampler_fir.sv  - shift-add constant bypass (89 / 99) vs $mul
//                             reference, both INVERSE_SINC variants, reset /
//                             clk_en / phase paths, boundary + random inputs
//   rtl/oversampler2_fir.sv - stage-2 MAC vs $mul reference, boundaries
//   rtl/audio_dsp.sv        - comp/glitch/ns2 on-off, dither scale bounds,
//                             off_factor / prev_big / crossing boundaries,
//                             saturation rails
//   rtl/calib_regs.sv       - all 13 addresses x payload set x readback,
//                             SUPPORT_GAIN_WR / SUPPORT_NS_COEFF_WR 0 and 1
//   rtl/jtagg_calib_loader.sv - full ER2 protocol sweep (all-value chunks,
//                             0x60/0x7F as data, partial, restart, we pulse)
// Checks print [COV] PASS/FAIL per section; the runner gates on exit code.
module cov_unit;

    logic clk = 0;
    always #5 clk = ~clk;
    int errors = 0;

    task automatic check(input bit ok, input string what);
        if (!ok) begin
            errors++;
            $display("[COV] FAIL %0s", what);
        end
    endtask

    // ==========================================================================
    // oversampler_fir: bypass constant multiply, both INVERSE_SINC variants
    // ==========================================================================
    localparam int FIR_WIDTH = 24;
    logic fir_rst = 1, fir_clk_en = 1, fir_fd = 0;
    logic [5:0] fir_bit_cnt = 6'd1;
    logic [FIR_WIDTH-1:0] fir_l = 0, fir_r = 0;
    logic [FIR_WIDTH-1:0] fir0_l, fir0_r, fir1_l, fir1_r;

    oversampler_fir #(.WIDTH(FIR_WIDTH), .INVERSE_SINC(0)) fir0 (
        .clk_i(clk), .rst_i(fir_rst), .clk_en_i(fir_clk_en),
        .frame_done_i(fir_fd), .bit_cnt_i(fir_bit_cnt),
        .left_data_i(fir_l), .right_data_i(fir_r),
        .left_data_o(fir0_l), .right_data_o(fir0_r));
    oversampler_fir #(.WIDTH(FIR_WIDTH), .INVERSE_SINC(1)) fir1 (
        .clk_i(clk), .rst_i(fir_rst), .clk_en_i(fir_clk_en),
        .frame_done_i(fir_fd), .bit_cnt_i(fir_bit_cnt),
        .left_data_i(fir_l), .right_data_i(fir_r),
        .left_data_o(fir1_l), .right_data_o(fir1_r));

    // TB-only $mul reference for the bypass product: expected accum after
    // the trigger cycle = coeff0 * x, coeff0 = -89 (flat) / -99 (inv-sinc).
    function automatic logic signed [55:0] ref_bypass(input logic signed [FIR_WIDTH-1:0] x,
                                                      input bit is);
        logic signed [63:0] c;
        c = is ? -64'sd99 : -64'sd89;
        return c * $signed(x);
    endfunction

    // Probe the internal accumulators right after the trigger edge.
    wire signed [55:0] acc0_l = fir0.accum_l, acc0_r = fir0.accum_r;
    wire signed [55:0] acc1_l = fir1.accum_l, acc1_r = fir1.accum_r;

    int fir_frames = 0;

    task automatic fir_frame(input [FIR_WIDTH-1:0] l, input [FIR_WIDTH-1:0] r);
        logic [63:0] e0l, e0r, e1l, e1r;
        begin
            fir_l = l; fir_r = r;
            @(negedge clk);
            fir_fd = 1; fir_bit_cnt = 6'd0;
            @(negedge clk);
            // one MCK after the trigger edge the accum must hold coeff0*x
            e0l = $unsigned(ref_bypass($signed(l), 0));
            e0r = $unsigned(ref_bypass($signed(r), 0));
            e1l = $unsigned(ref_bypass($signed(l), 1));
            e1r = $unsigned(ref_bypass($signed(r), 1));
            check(acc0_l === e0l[55:0], "fir0 bypass L");
            check(acc0_r === e0r[55:0], "fir0 bypass R");
            check(acc1_l === e1l[55:0], "fir1 bypass L");
            check(acc1_r === e1r[55:0], "fir1 bypass R");
            fir_fd = 0;
            fir_bit_cnt = 6'd1;
            // let the 64-step phase-0 MAC finish
            repeat (70) @(negedge clk);
            fir_frames++;
        end
    endtask

    int i;
    logic [23:0] v;
    initial begin
        repeat (4) @(negedge clk);
        fir_rst = 0;
        // bypass boundary vectors (both sign rails, +/-1, half rails)
        fir_frame(24'h000000, 24'h000000);
        fir_frame(24'h000001, -24'sd1);
        fir_frame(24'h7FFFFF, -24'sd8388608);
        fir_frame(-24'sd8388608, 24'h7FFFFF);
        fir_frame(24'h400000, -24'sd4194304);
        fir_frame(24'h555555, -24'sd555555);
        // random sweep: bypass product must equal the $mul reference
        for (i = 0; i < 300; i++) begin
            fir_frame($random, $random);
        end
        // rst mid-MAC then clk_en gating path
        fir_frame(24'h123456, -24'sd654321);
        @(negedge clk); fir_rst = 1; repeat (3) @(negedge clk); fir_rst = 0;
        fir_clk_en = 0; fir_frame(24'h010203, 24'h040506);  // ignored (clk_en=0)
        fir_clk_en = 1;
        fir_frame(24'h010203, 24'h040506);
        // phase-1 half-band path (bit_cnt wrap) + idle branch (no frame)
        repeat (5) begin
            @(negedge clk); fir_bit_cnt = 6'd63;
            @(negedge clk); fir_bit_cnt = 6'd0;
        end
        fir_bit_cnt = 6'd1;
        repeat (10) @(negedge clk);
        $display("[COV] fir frames=%0d", fir_frames);

        // ==========================================================================
        // oversampler2_fir (stage 2): MAC vs $mul reference
        // ==========================================================================
        run_stage2();
        run_dsp();
        run_calib();
        run_loader();
        if (errors == 0) $display("[COV] ALL PASS");
        else $display("[COV] %0d ERRORS", errors);
        $finish;
    end

    // --------------------------------------------------------------------------
    logic s2_trig = 0;
    logic [23:0] s2_l = 0, s2_r = 0, s2_ol, s2_or;
    oversampler2_fir #(.WIDTH(24)) s2 (
        .clk_i(clk), .rst_i(1'b0), .trigger_i(s2_trig),
        .left_data_i(s2_l), .right_data_i(s2_r),
        .left_data_o(s2_ol), .right_data_o(s2_or));
    wire signed [55:0] s2_acc_l = s2.accum_l, s2_acc_r = s2.accum_r;

    function automatic logic signed [24:0] s2_coeff(input logic [3:0] idx);
        case (idx)
            4'd0:  s2_coeff = -25'sd3914;
            4'd1:  s2_coeff = 25'sd32916;
            4'd2:  s2_coeff = -25'sd147712;
            4'd3:  s2_coeff = 25'sd477531;
            4'd4:  s2_coeff = -25'sd1341425;
            4'd5:  s2_coeff = 25'sd5176900;
            4'd6:  s2_coeff = 25'sd5176900;
            4'd7:  s2_coeff = -25'sd1341425;
            4'd8:  s2_coeff = 25'sd477531;
            4'd9:  s2_coeff = -25'sd147712;
            4'd10: s2_coeff = 25'sd32916;
            4'd11: s2_coeff = -25'sd3914;
            default: s2_coeff = 25'sd0;
        endcase
    endfunction

    function automatic logic signed [23:0] s2_sat(input logic signed [55:0] v);
        logic signed [32:0] sh;
        sh = v >>> 23;
        if (sh > 33'sd8388607) return 24'h7FFFFF;
        if (sh < -33'sd8388608) return -24'sd8388608;
        return sh[23:0];
    endfunction

    logic signed [23:0] s2_hl [0:11];
    logic signed [23:0] s2_hr [0:11];
    initial for (i = 0; i < 12; i++) begin s2_hl[i] = 0; s2_hr[i] = 0; end

    task automatic s2_sample(input [23:0] l, input [23:0] r);
        logic signed [55:0] exp_l, exp_r;
        begin
            for (int k = 11; k > 0; k--) begin
                s2_hl[k] = s2_hl[k-1]; s2_hr[k] = s2_hr[k-1];
            end
            s2_hl[0] = $signed(l); s2_hr[0] = $signed(r);
            s2_l = l; s2_r = r;
            @(negedge clk); s2_trig = 1;
            @(negedge clk); s2_trig = 0;
            // phase1 output at the trigger edge = x[m-5] (hist[4] pre-shift)
            check($signed(s2_ol) === s2_hl[5] && $signed(s2_or) === s2_hr[5],
                  "s2 phase1 = x[m-5]");
            // every MAC step: accum must equal the partial $mul reference sum
            exp_l = 0; exp_r = 0;
            for (int m = 0; m < 12; m++) begin
                @(negedge clk);   // step m executed at the posedge before this
                exp_l += $signed(s2_coeff(m[3:0])) * s2_hl[m];
                exp_r += $signed(s2_coeff(m[3:0])) * s2_hr[m];
                check(s2_acc_l === exp_l && s2_acc_r === exp_r,
                      $sformatf("s2 mac step %0d", m));
            end
            repeat (2) @(negedge clk);
            check($signed(s2_ol) === s2_sat(exp_l) &&
                  $signed(s2_or) === s2_sat(exp_r), "s2 phase0 output");
        end
    endtask

    task automatic run_stage2();
        begin
            s2_sample(24'h000000, 24'h000000);
            s2_sample(24'h7FFFFF, -24'sd8388608);
            s2_sample(-24'sd8388608, 24'h7FFFFF);
            for (i = 0; i < 40; i++) s2_sample($random, $random);
        end
    endtask

    // --------------------------------------------------------------------------
    // audio_dsp: compensation / dither / NS paths and saturation rails
    // --------------------------------------------------------------------------
    logic dsp_upd = 0;
    logic [23:0] dsp_l = 0, dsp_r = 0;
    logic dsp_comp = 0, dsp_gl = 0, dsp_ns2 = 1;
    logic signed [15:0] off_l = 0, off_r = 0, gp_l = 0, gn_l = 0,
                        gp_r = 0, gn_r = 0, gl_l = 0, gl_r = 0;
    logic [8:0] dsc = 9'd256, nsc = 9'd256;
    logic [15:0] dsp_ol, dsp_or;
    audio_dsp #(.IN_WIDTH(24), .OUT_WIDTH(16)) dsp (
        .clk_i(clk), .rst_i(1'b0), .dsp_update_i(dsp_upd),
        .left_data_i(dsp_l), .right_data_i(dsp_r),
        .comp_en_i(dsp_comp), .glitch_en_i(dsp_gl),
        .off_l_i(off_l), .off_r_i(off_r),
        .gain_pos_l_i(gp_l), .gain_neg_l_i(gn_l),
        .gain_pos_r_i(gp_r), .gain_neg_r_i(gn_r),
        .glitch_l_i(gl_l), .glitch_r_i(gl_r),
        .dither_scale_i(dsc), .ns_coeff_i(nsc), .ns2_en_i(dsp_ns2),
        .left_data_o(dsp_ol), .right_data_o(dsp_or));

    task automatic dsp_push(input [23:0] l, input [23:0] r);
        begin
            @(negedge clk);
            dsp_l = l; dsp_r = r; dsp_upd = 1;
            @(negedge clk);
            dsp_upd = 0;
        end
    endtask

    task automatic run_dsp();
        begin
            repeat (3) @(negedge clk);
            // neutral idle then every enable combination
            dsp_push(24'h000000, 24'h000000);
            dsp_comp = 1; off_l = 16'sd256; off_r = -16'sd256;
            dsp_push(24'h400000, -24'sd4194304);       // off_factor ramp region
            dsp_push(24'h100000, -24'sd1048576);       // |x|>>4 == 256 boundary
            dsp_push(24'h0FFFFF, 24'h0FFFFF);          // below boundary
            // gain extremes both signs, every gain input bit toggled
            gp_l = 16'sd32767; gn_l = -16'sd32768;
            gp_r = -16'sd32768; gn_r = 16'sd32767;
            dsp_push(24'h7FFFFF, -24'sd8388608);
            dsp_push(-24'sd8388608, 24'h7FFFFF);
            gp_l = -16'sd32768; gn_l = 16'sd32767;
            gp_r = 16'sd32767; gn_r = -16'sd32768;
            dsp_push(24'h7FFFFF, -24'sd8388608);
            dsp_push(-24'sd8388608, 24'h7FFFFF);
            gp_l = 16'hAAAA; gn_l = 16'h5555;
            gp_r = 16'h5555; gn_r = 16'hAAAA;
            dsp_push(24'h3C3C3C, -24'sd3914);
            gp_l = 16'h5555; gn_l = 16'hAAAA;
            gp_r = 16'hAAAA; gn_r = 16'h5555;
            dsp_push(-24'sd3947388, 24'h3C3C3C);
            // glitch crossing: sign flip with |prev| > 512
            dsp_gl = 1; gl_l = 16'sd8192; gl_r = -16'sd8192;
            dsp_push(24'sd100000, -24'sd100000);       // set prev_sign big
            dsp_push(-24'sd100000, 24'sd100000);       // crossing L and R
            dsp_push(24'sd100, -24'sd100);             // prev_small: no crossing
            dsp_push(-24'sd100, 24'sd100);             // crossing gated off
            dsp_gl = 0;
            // ns2 off (TPDF + 1st-order NS), ns_coeff bounds
            dsp_ns2 = 0; nsc = 9'd0;   dsc = 9'd0;
            dsp_push(24'h123456, -24'sd123456);
            nsc = 9'd511; dsc = 9'd511;
            dsp_push(24'h7FFFFF, 24'h800000);          // saturation rails
            dsp_push(-24'sd8388608, 24'h7FFFFF);
            dsp_ns2 = 1; dsc = 9'd256; nsc = 9'd256;
            for (i = 0; i < 200; i++) dsp_push($random, $random);
            dsp_comp = 0; off_l = 0; off_r = 0;
            gp_l = 0; gn_l = 0; gp_r = 0; gn_r = 0;
        end
    endtask

    // --------------------------------------------------------------------------
    // calib_regs: full address sweep, readback mirror, SUPPORT_* 0/1
    // --------------------------------------------------------------------------
    logic        cr_we = 0;
    logic [3:0]  cr_addr = 0;
    logic [23:0] cr_data = 0;
    logic [3:0]  cr_raddr = 0;
    logic        cr_rst = 0;
    logic [31:0] cr_rd, cr_rd_frozen;
    calib_regs #(.SUPPORT_GAIN_WR(0), .SUPPORT_NS_COEFF_WR(0)) cr_hil (
        .clk_i(clk), .rst_i(cr_rst), .we_i(cr_we), .addr_i(cr_addr),
        .data_i(cr_data), .rd_addr_i(cr_raddr), .rdata_o(cr_rd));
    calib_regs #(.SUPPORT_GAIN_WR(1), .SUPPORT_NS_COEFF_WR(1)) cr_full (
        .clk_i(clk), .rst_i(cr_rst), .we_i(cr_we), .addr_i(cr_addr),
        .data_i(cr_data), .rd_addr_i(cr_raddr), .rdata_o(cr_rd_frozen));

    task automatic cr_write(input [3:0] a, input [23:0] d);
        begin
            @(negedge clk);
            // point rd_addr at the register being written so every payload
            // bit transition is visible on rdata_o (toggle coverage + checks)
            cr_raddr = a;
            cr_we = 1; cr_addr = a; cr_data = d;
            @(negedge clk);
            cr_we = 0;
        end
    endtask

    task automatic cr_check(input [3:0] a, input [23:0] d, input bit hil);
        logic [31:0] got, exp;
        logic [23:0] v;
        begin
            @(negedge clk);
            cr_raddr = a;
            @(negedge clk);
            got = hil ? cr_rd : cr_rd_frozen;
            v = d;
            case (a)
                4'd0:  exp = {8'hC5, 20'd0, v[3:0]};
                4'd9:  exp = hil ? {8'hC5, 6'd0, 9'd256, v[8:0]}
                                 : {8'hC5, 6'd0, v[17:9], v[8:0]};
                4'd10: exp = {8'hC5, 21'd0, v[2:0]};
                4'd11: exp = {8'hC5, 19'd0, v[4:0]};
                4'd12: exp = {8'hC5, 23'd0, v[0]};
                default: begin
                    exp = {8'hC5, {8{v[15]}}, v[15:0]};
                    if (a >= 4'd3 && a <= 4'd6 && hil) exp = 32'hC5000000;
                end
            endcase
            check(got === exp, $sformatf("calib rd a=%0d hil=%0b got=%08h exp=%08h",
                                         a, hil, got, exp));
        end
    endtask

    task automatic run_calib();
        logic [23:0] payloads [0:5];
        begin
            payloads[0] = 24'h000000; payloads[1] = 24'hFFFFFF;
            payloads[2] = 24'h00FFFF; payloads[3] = 24'h800000;
            payloads[4] = 24'h7FFFFF; payloads[5] = 24'h123456;
            for (int p = 0; p < 6; p++) begin
                for (int a = 0; a < 13; a++) begin
                    cr_write(a[3:0], payloads[p]);
                    cr_check(a[3:0], payloads[p], 1);
                    cr_check(a[3:0], payloads[p], 0);
                end
            end
            // illegal address (13..15) write is ignored, readback default 0
            cr_write(4'd13, 24'hABCDEF);
            cr_check(4'd13, 24'h000000, 1);
            // reset path
            @(negedge clk);
            cr_we = 1; cr_addr = 4'd1; cr_data = 24'h55AA55;
            cr_rst = 1;
            @(negedge clk);
            cr_we = 0; cr_rst = 0;
            cr_check(4'd1, 24'h000000, 1);
        end
    endtask

    // --------------------------------------------------------------------------
    // jtagg_calib_loader: ER2 protocol sweep (all chunk values as data)
    // --------------------------------------------------------------------------
    logic        ld_tog = 0;
    logic [6:0]  ld_wd = 0;
    logic        ld_we;
    logic [3:0]  ld_a;
    logic [23:0] ld_d;
    jtagg_calib_loader ld (
        .clk_i(clk), .rst_i(1'b0),
        .er2_wr_toggle_i(ld_tog), .er2_wdata_i(ld_wd),
        .we_o(ld_we), .addr_o(ld_a), .data_o(ld_d),
        .last_addr_o(), .last_data_o());

    int ld_writes = 0;
    logic [3:0] ld_wa;
    logic [23:0] ld_wd_q;
    always @(posedge clk) if (ld_we) begin
        ld_writes++; ld_wa = ld_a; ld_wd_q = ld_d;
    end

    task automatic ld_send(input [6:0] v);
        begin
            ld_wd = v;
            #1 ld_tog = ~ld_tog;
            #1;
            repeat (5) @(posedge clk);
            #1;
        end
    endtask

    task automatic ld_image(input [3:0] a, input [23:0] d);
        logic [27:0] w;
        begin
            w = {a, d};
            ld_send(7'h60);
            for (int k = 0; k < 4; k++) ld_send(w[7*k +: 7]);
        end
    endtask

    task automatic ld_expect(input [3:0] a, input [23:0] d, input string what);
        begin
            check(ld_writes == 1 && ld_wa === a && ld_wd_q === d,
                  $sformatf("%0s got a=%0h d=%06h n=%0d", what, ld_wa, ld_wd_q,
                            ld_writes));
            ld_writes = 0;
        end
    endtask

    task automatic run_loader();
        logic [27:0] w;
        begin
            repeat (3) @(posedge clk);
            // chunk values that collide with control codes stay data
            ld_image(4'hA, 24'h70307F);
            ld_expect(4'hA, 24'h70307F, "chunks 7F/60");
            ld_image(4'h9, 24'h1D61B2);
            ld_expect(4'h9, 24'h1D61B2, "chunks incl 75");
            // every 7-bit value as chunk 1 of an image (transport-verified)
            for (int c = 0; c < 128; c++) begin
                w = {4'h3, 24'h0} | (28'(c) << 7);
                ld_send(7'h60);
                ld_send(w[6:0]);
                ld_send(w[13:7]);
                ld_send(w[20:14]);
                ld_send(w[27:21]);
                ld_expect(4'h3, w[23:0], $sformatf("chunk1=%02h", c));
            end
            // random images: full addr 0..15 and data range so every
            // addr_o/data_o/last_* bit toggles both directions
            for (i = 0; i < 300; i++) begin
                logic [3:0] ra;
                logic [23:0] rd;
                ra = $random; rd = $random;
                ld_image(ra, rd);
                ld_expect(ra, rd, "random image");
            end
            // idle traffic ignored
            ld_send(7'h70); ld_send(7'h7F); ld_send(7'h04);
            check(ld_writes == 0, "idle traffic ignored");
            // double START mid-image restarts the counter
            ld_send(7'h60); ld_send(7'h01); ld_send(7'h60);
            ld_send(7'h02); ld_send(7'h03); ld_send(7'h04);
            ld_expect(4'h0, 24'h080C01, "double start restart");
            // partial image (3 chunks) does not commit
            ld_send(7'h60); ld_send(7'h01); ld_send(7'h02); ld_send(7'h03);
            check(ld_writes == 0, "partial no commit");
            ld_send(7'h04);
            ld_expect(4'h0, 24'h080C01, "partial completes");
            // we_o single-cycle pulse
            #1;
            check(!ld_we, "we single cycle");
        end
    endtask

    initial begin #600000000; $fatal(1, "cov_unit timeout"); end
endmodule
