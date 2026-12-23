`timescale 1ns/1ps
// Stage-value dump for bit-true software comparison (sim/bittrue/compare.py).
//
// Drives I2S stimulus (build/bittrue/stimulus.hex) into i2s_top (FIFO + OS)
// and records, as signed decimal text, the value at each pipeline stage:
//   rx.txt      receiver output per frame        idx L R            (24-bit)
//   fir_in.txt  sample shifted into FIR history  idx L R            (24-bit)
//   dsp_in.txt  FIR output at each dsp_update    idx cycle bit_cnt L R
//               dither_l dither_r err_l err_r lfsr_l1 lfsr_l2 lfsr_r1 lfsr_r2
//   dsp_out.txt DSP 16-bit output per update     idx L R
//   tx.txt      PCM56 serial decoded             idx L R            (16-bit)
// Internal DSP state (dither/error/LFSR) is dumped so the software model can
// be seeded/checked exactly instead of guessing cycle alignment.
module stage_probe_tb;

    logic mck = 1'b0;
    logic rst_n = 1'b0;
    logic bck = 1'b0;
    logic lrck = 1'b1;
    logic data = 1'b0;
    wire bck2, le2, sdo2, bck3, le3, sdo3;

`ifdef BT_LJ
    localparam int FORMAT_I2S = 0;
`else
    localparam int FORMAT_I2S = 1;
`endif
`ifdef BT_NOS
    localparam int ENABLE_OS = 0;
`else
    localparam int ENABLE_OS = 1;
`endif
`ifdef BT_MCK_DIV8
    localparam int MCK_PER_BCK = 8;
`elsif BT_MCK_DIV2
    localparam int MCK_PER_BCK = 2;
`else
    localparam int MCK_PER_BCK = 4;
`endif

`ifdef BT_IS
    localparam int INVERSE_SINC = 1;
`else
    localparam int INVERSE_SINC = 0;
`endif
`ifdef BT_NO_HR
    localparam int INVERSE_SINC_HEADROOM = 0;
`else
    localparam int INVERSE_SINC_HEADROOM = 1;
`endif
`ifdef BT_PREFILL
    localparam int FIFO_PREFILL = 64;    // = half of 128-deep FIFO below
    localparam int FIFO_ADDR_WIDTH = 7;
`else
    localparam int FIFO_PREFILL = 0;
    localparam int FIFO_ADDR_WIDTH = 12;
`endif
`ifdef BT_SLOT24_RX20
    localparam int RX_WIDTH = 20;
    localparam int SLOT_BITS = 24;
`else
    localparam int RX_WIDTH = 24;
    localparam int SLOT_BITS = 32;
`endif

`ifdef BT_DC
    localparam int DC_BLOCK_P = 1;
`else
    localparam int DC_BLOCK_P = 0;
`endif
`ifdef BT_COMP
    localparam int CALIB_CTRL_P = 3;  // bit0 comp + bit1 glitch
    localparam int CAL_OFF_L_P = 300;
    localparam int CAL_OFF_R_P = -200;
    localparam int CAL_GLITCH_L_P = 150;
    localparam int CAL_GLITCH_R_P = -100;
`else
    localparam int CALIB_CTRL_P = 0;
    localparam int CAL_OFF_L_P = 0;
    localparam int CAL_OFF_R_P = 0;
    localparam int CAL_GLITCH_L_P = 0;
    localparam int CAL_GLITCH_R_P = 0;
`endif
`ifdef BT_XFADE_LOG2
    localparam int XFADE_LOG2 = `BT_XFADE_LOG2;
`else
    localparam int XFADE_LOG2 = 2;   // production default (Tier 0)
`endif
// OS4 builds (compile with -DOS4; i2s_top then defaults OS_FACTOR=4):
// four 16-BCK LE windows per frame, LE high 15 BCK / low 1 BCK, and two
// extra stage probes (fir2_in/fir2_out, see below).
`ifdef OS4
    localparam int LE_HIGH_BCK = 15;
`else
    localparam int LE_HIGH_BCK = 16;
`endif
    i2s_top #(.FORMAT_I2S(FORMAT_I2S), .ENABLE_FIFO(1), .ENABLE_OS(ENABLE_OS),
              .MCK_PER_BCK(MCK_PER_BCK), .INVERSE_SINC(INVERSE_SINC),
              .INVERSE_SINC_HEADROOM(INVERSE_SINC_HEADROOM),
              .FIFO_PREFILL(FIFO_PREFILL), .FIFO_ADDR_WIDTH(FIFO_ADDR_WIDTH),
              .RX_WIDTH(RX_WIDTH),
              .SLOT_BITS(SLOT_BITS), .SLIP_XFADE_LOG2(XFADE_LOG2), .DC_BLOCK(DC_BLOCK_P), .CALIB_INIT_CTRL(CALIB_CTRL_P), .CAL_OFF_L_Q8(CAL_OFF_L_P), .CAL_OFF_R_Q8(CAL_OFF_R_P), .CAL_GLITCH_L_Q8(CAL_GLITCH_L_P), .CAL_GLITCH_R_Q8(CAL_GLITCH_R_P)) dut (
        .mck_i(mck), .rst_ni(rst_n),
        .lrck_i(lrck), .bck_i(bck), .data_i(data),
        .bck2_o(bck2), .le2_o(le2), .sdo2_o(sdo2),
        .bck3_o(bck3), .le3_o(le3), .sdo3_o(sdo3)
    );

    // Clock periods via plusargs (ns, real): nominal mck_half=20 (256Fs at
    // the TB's nominal Fs), bck_half=80 (64Fs). Sweep examples:
    //   512Fs: -DBT_MCK_DIV8 +mck_half=10
    //   128Fs: -DBT_MCK_DIV2 +mck_half=40
    //   input drift slow/fast: +bck_half=88 / +bck_half=72
    //   async phase offset: +bck_phase=37
    real mck_half = 20.0;
    real bck_half = 80.0;
    real bck_phase = 0.0;
    initial begin : clocks
        void'($value$plusargs("mck_half=%f", mck_half));
        void'($value$plusargs("bck_half=%f", bck_half));
        void'($value$plusargs("bck_phase=%f", bck_phase));
        fork
            forever #(mck_half) mck = ~mck;
            begin
                #(bck_phase);
                forever #(bck_half) bck = ~bck;
            end
        join_none
    end

    longint cycle = 0;
    logic started = 1'b0;  // set after final reset release; ignore earlier reset-pulse activity
    always @(posedge mck) cycle <= cycle + 1;

    // ---- stimulus -----------------------------------------------------------
    localparam int MAX_FRAMES = 32768;
    logic [23:0] stim [0:MAX_FRAMES*2];
    int n_frames;
    int tx_idx = 0;

    // I2S: LRCK low = left, 1 dummy bit, then MSB. LJ: LRCK high = left,
    // MSB in the first bit after the LRCK edge.
    task automatic send_slot(input logic is_left, input [23:0] word);
        if (FORMAT_I2S) begin
            @(negedge bck);
            lrck = is_left ? 1'b0 : 1'b1;
            data = 1'b0;
            for (int i = 23; i >= 24 - RX_WIDTH; i--) begin
                @(negedge bck);
                data = word[i];
            end
            for (int i = 0; i < SLOT_BITS - 1 - RX_WIDTH; i++) begin
                @(negedge bck);
                data = 1'b0;
            end
        end else begin
            @(negedge bck);
            lrck = is_left ? 1'b1 : 1'b0;
            data = word[23];
            for (int i = 22; i >= 0; i--) begin
                @(negedge bck);
                data = word[i];
            end
            for (int i = 0; i < 8; i++) begin
                @(negedge bck);
                data = 1'b0;
            end
        end
    endtask

    string outdir;
    initial begin : source
        string stim_path;
        if (!$value$plusargs("outdir=%s", outdir)) outdir = "build/bittrue";
        if (!$value$plusargs("stim=%s", stim_path))
            stim_path = {outdir, "/stimulus.hex"};
        $readmemh(stim_path, stim);
        n_frames = stim[0];
        forever begin
            logic [23:0] lword, rword;
            if (tx_idx < n_frames) begin
                lword = stim[1 + tx_idx*2];
                rword = stim[1 + tx_idx*2 + 1];
            end else begin
                lword = '0;
                rword = '0;
            end
            send_slot(1'b1, lword);
            send_slot(1'b0, rword);
            tx_idx++;
        end
    end

    // ---- stage probes ---------------------------------------------------------
    int fd_rx, fd_fir_in, fd_dsp_in, fd_dsp_out, fd_tx, fd_cond, fd_trig, fd_fir1;
    int n_rx = 0, n_fir_in = 0, n_dsp = 0, n_tx = 0, n_cond = 0, n_trig = 0, n_fir1 = 0;
    int x_errors = 0;

    task automatic check_x(input logic [63:0] val, input string what);
        if (^val === 1'bx) begin
            x_errors++;
            if (x_errors <= 5)
                $display("[BITTRUE] X/Z detected in %s at cycle %0d", what, cycle);
        end
    endtask

    // Receiver output: frame_done is a 1-BCK registered pulse, data valid
    // during that cycle.
    always @(posedge bck) begin
        if (started && dut.rx_frame_done) begin
            check_x({dut.rx_left_data, dut.rx_right_data}, "rx");
            $fwrite(fd_rx, "%0d %0d %0d\n", n_rx,
                    $signed(dut.rx_left_data), $signed(dut.rx_right_data));
            n_rx++;
        end
    end

    // FIR input: value shifted into history on frame trigger (MCK burst).
    always @(posedge mck) begin
        if (started && dut.oversampler_inst.frame_trigger) begin
            check_x({dut.stage_left_in, dut.stage_right_in}, "fir_in");
            $fwrite(fd_fir_in, "%0d %0d %0d\n", n_fir_in,
                    $signed(dut.stage_left_in), $signed(dut.stage_right_in));
            n_fir_in++;
        end
    end

    // Conditioning (dc_block bypass + slip_xfade) probe: capture inputs at
    // cond_update edge, dump registered output two MCK later (slip_xfade
    // is a 2-stage pipeline: output registers one MCK after update).
    logic [1:0] cond_pending = 2'b00;
    logic [23:0] cond_in_l_q, cond_in_r_q;
    logic [23:0] fifo_l_q, fifo_r_q;
    logic signed [31:0] dc_est_l_q, dc_est_r_q;
    logic cond_slip_q, cond_en_q, dc_en_q;
    logic [2:0] cond_log2_q;
    logic [4:0] dc_shift_q;
    always @(posedge mck) begin
        if (cond_pending[1]) begin
            check_x({dut.cond_left, dut.cond_right}, "cond_out");
            $fwrite(fd_cond, "%0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d\n", n_cond,
                    $signed(fifo_l_q), $signed(fifo_r_q),
                    $signed(cond_in_l_q), $signed(cond_in_r_q),
                    dc_en_q, dc_shift_q, dc_est_l_q, dc_est_r_q,
                    cond_slip_q, cond_en_q, cond_log2_q,
                    $signed(dut.cond_left), $signed(dut.cond_right));
            n_cond++;
        end
        if (started && dut.cond_update) begin
            fifo_l_q <= dut.stage_left_in;
            fifo_r_q <= dut.stage_right_in;
            cond_in_l_q <= dut.dc_left;
            cond_in_r_q <= dut.dc_right;
            dc_en_q <= dut.cal_dc_en;
            dc_shift_q <= dut.cal_dc_shift;
            dc_est_l_q <= dut.dc_block_inst.dc_l;
            dc_est_r_q <= dut.dc_block_inst.dc_r;
            cond_slip_q <= dut.slip_event;
            cond_en_q   <= dut.cal_xfade_en;
            cond_log2_q <= dut.cal_xfade_log2;
        end
        cond_pending <= {cond_pending[0], started && dut.cond_update};
    end

    // Precomp probe at frame_trigger: cond input -> z (pre_next combinational;
    // bypass = cond itself when INVERSE_SINC=0).
    always @(posedge mck) begin
        if (started && dut.oversampler_inst.frame_trigger) begin
            $fwrite(fd_trig, "%0d %0d %0d %0d %0d\n", n_trig,
                    $signed(dut.cond_left), $signed(dut.cond_right),
                    $signed(dut.oversampler_inst.pre_next_l),
                    $signed(dut.oversampler_inst.pre_next_r));
            n_trig++;
        end
    end
`ifdef OS4
    // FIR1 output as captured by stage-2 triggers (bit_cnt 0/32):
    // presentation order phase1, phase0 alternating.
    always @(posedge mck) begin
        if (started && dut.stage_pos_ce &&
            (dut.stage_bit_cnt == 6'd0 || dut.stage_bit_cnt == 6'd32)) begin
            $fwrite(fd_fir1, "%0d %0d %0d %0d\n", n_fir1, dut.stage_bit_cnt,
                    $signed(dut.os_left_data), $signed(dut.os_right_data));
            n_fir1++;
        end
    end
`endif

    // DSP input + internal state at the update edge (pre-update values),
    // DSP output one MCK later.
    logic dsp_out_pending = 1'b0;
    int dsp_out_idx = 0;
    always @(posedge mck) begin
        if (dsp_out_pending) begin
            check_x({dut.dsp_left_data, dut.dsp_right_data}, "dsp_out");
            $fwrite(fd_dsp_out, "%0d %0d %0d\n", dsp_out_idx,
                    $signed(dut.dsp_left_data), $signed(dut.dsp_right_data));
            dsp_out_pending <= 1'b0;
        end
        if (started && dut.dsp_update) begin
            check_x({dut.dsp_in_left, dut.dsp_in_right}, "dsp_in");
            check_x({dut.dsp_inst.err_l, dut.dsp_inst.err_r}, "dsp_err");
            $fwrite(fd_dsp_in, "%0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d\n",
                    n_dsp, cycle, dut.stage_bit_cnt,
                    $signed(dut.dsp_in_left), $signed(dut.dsp_in_right),
                    $signed(dut.dsp_inst.dither_l_ext), $signed(dut.dsp_inst.dither_r_ext),
                    $signed(dut.dsp_inst.err_l), $signed(dut.dsp_inst.err_r),
                    dut.dsp_inst.lfsr_l1, dut.dsp_inst.lfsr_l2,
                    dut.dsp_inst.lfsr_r1, dut.dsp_inst.lfsr_r2,
                    $signed(dut.dsp_inst.err2_l), $signed(dut.dsp_inst.err2_r),
                    $signed(dut.dsp_inst.prev_rpdf_l), $signed(dut.dsp_inst.prev_rpdf_r),
                    $signed(dut.dsp_inst.xc_l), $signed(dut.dsp_inst.xc_r));
            dsp_out_idx <= n_dsp;
            dsp_out_pending <= 1'b1;
            n_dsp++;
        end
    end

    // PCM56 serial decoder.
    logic [15:0] shift_l = '0, shift_r = '0;
    always @(posedge bck2) shift_l <= {shift_l[14:0], sdo2};
    always @(posedge bck3) shift_r <= {shift_r[14:0], sdo3};
    always @(negedge le2) begin
        if (started && fd_tx != 0) begin
            #1;
            check_x({shift_l, shift_r}, "tx");
            $fwrite(fd_tx, "%0d %0d %0d\n", n_tx,
                    $signed(shift_l), $signed(shift_r));
            n_tx++;
        end
    end

    // Protocol assertion: LE high for 16 BCK (OS2/NOS) or 15 BCK (OS4) per word.
    // OS4: LE high 15 BCK / low 1 BCK per the I2S spec for 4x oversampling.
    `ifdef OS4
    localparam int LE_HIGH_BCK_EXPECT = 15;
    `else
    localparam int LE_HIGH_BCK_EXPECT = 16;
    `endif
    int le_high_cycles = 0;
    int proto_errors = 0;
    always @(posedge bck2) begin
        if (started) begin
            if (le2) le_high_cycles++;
            else if (le_high_cycles != 0) begin
                if (le_high_cycles != LE_HIGH_BCK_EXPECT) begin
                    proto_errors++;
                    if (proto_errors <= 5)
                        $display("[BITTRUE] LE width %0d BCK cycles, expected %0d",
                                 le_high_cycles, LE_HIGH_BCK_EXPECT);
                end
                le_high_cycles = 0;
            end
        end
    end

    initial begin
        // outdir is set by the source initial block at time 0; wait a tick
        // so the plusarg parse has happened before opening files.
        #1;
        fd_rx      = $fopen({outdir, "/rx.txt"}, "w");
        fd_fir_in  = $fopen({outdir, "/fir_in.txt"}, "w");
        fd_dsp_in  = $fopen({outdir, "/dsp_in.txt"}, "w");
        fd_dsp_out = $fopen({outdir, "/dsp_out.txt"}, "w");
        fd_tx      = $fopen({outdir, "/tx.txt"}, "w");
        fd_cond    = $fopen({outdir, "/cond.txt"}, "w");
        fd_trig    = $fopen({outdir, "/trig.txt"}, "w");
        fd_fir1    = $fopen({outdir, "/fir1.txt"}, "w");
        if (!fd_rx || !fd_fir_in || !fd_dsp_in || !fd_dsp_out || !fd_tx || !fd_cond || !fd_trig || !fd_fir1)
            $fatal(1, "[BITTRUE] cannot open dump files under build/bittrue/");
        // Same reset-edge sequence as os_top_tb (async-reset-dependent state).
        rst_n = 1'b0;
        repeat (20) @(posedge mck);
        rst_n = 1'b1;
        repeat (20) @(posedge mck);
        rst_n = 1'b0;
        repeat (10) @(posedge mck);
        rst_n = 1'b1;
        repeat (5) @(posedge mck);
        started = 1'b1;
        wait (tx_idx > n_frames + 30);
        repeat (40) @(posedge dut.clean_frame_done);
        $fclose(fd_rx); $fclose(fd_fir_in); $fclose(fd_dsp_in);
        $fclose(fd_dsp_out); $fclose(fd_tx); $fclose(fd_cond); $fclose(fd_trig); $fclose(fd_fir1);
        $display("[BITTRUE] dumped rx=%0d fir_in=%0d dsp=%0d tx=%0d from %0d stimulus frames",
                 n_rx, n_fir_in, n_dsp, n_tx, n_frames);
        if (x_errors != 0)
            $fatal(1, "[BITTRUE] %0d X/Z values detected in stage dumps", x_errors);
        if (proto_errors != 0)
            $fatal(1, "[BITTRUE] %0d LE protocol errors", proto_errors);
        $finish;
    end

    initial begin
        #400000000;
        $fatal(1, "[BITTRUE] timeout (tx_idx=%0d)", tx_idx);
    end
endmodule
