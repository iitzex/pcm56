`timescale 1ns/1ps
// ==============================================================================
// Tier 0 unit TB: slip_xfade (bit-true dump for check_xfade_dump.py) +
// jitter_monitor (slip_count / sample packing / fill+period min-max checks).
//
// One update per frame interval (random 6..12 clk cycles). update_i,
// slip_i (to monitor) and rx_frame_done_i pulse together at the start of
// the interval; fill/mute/valid are held for the whole interval, so the
// monitor sample emitted a few cycles later must carry this frame's
// fill/mute/valid, slip bit = this frame's slip, period = cycles since
// the previous frame_done. First frame after reset emits no sample
// (have_first). Mid-run resets (at 1/3 and 2/3) restart all expectations
// and are dumped as "R" lines for the checker.
//
// Dump format (plusarg out=path, seed=N, frames=N):
//   R
//   U <left> <right> <slip> <en> <log2> <out_left> <out_right>   (signed dec)
// ==============================================================================
module xfade_unit_tb;
    logic clk = 1'b0;
    always #5 clk = ~clk;

    logic        rst = 1'b1;
    logic        update = 1'b0;
    logic        slip = 1'b0;
    logic        en = 1'b1;
    logic [2:0]  log2_len = 3'd2;
    logic [23:0] left_in = '0, right_in = '0;
    logic [23:0] left_out, right_out;

    slip_xfade dut (
        .clk_i(clk), .rst_i(rst), .update_i(update), .slip_i(slip),
        .en_i(en), .log2_len_i(log2_len),
        .left_data_i(left_in), .right_data_i(right_in),
        .left_data_o(left_out), .right_data_o(right_out)
    );

    logic        rx_frame_done = 1'b0;
    logic [12:0] fifo_fill = '0;
    logic        fifo_valid = 1'b1;
    logic        mute = 1'b0;
    logic        sample_valid;
    logic [31:0] sample_o;
    logic [15:0] period_min, period_max;
    logic [12:0] fill_min, fill_max;
    logic [31:0] slip_count, frame_count;

    jitter_monitor mon (
        .mck_i(clk), .rst_i(rst), .rx_frame_done_i(rx_frame_done),
        .bck_i(clk), .fifo_fill_i(fifo_fill), .slip_i(update && slip),
        .fifo_valid_i(fifo_valid), .mute_i(mute),
        .sample_valid_o(sample_valid), .sample_o(sample_o),
        .period_min_o(period_min), .period_max_o(period_max),
        .fill_min_o(fill_min), .fill_max_o(fill_max),
        .slip_count_o(slip_count), .frame_count_o(frame_count)
    );

    integer fd;
    integer seed = 1;
    integer frames = 120000;
    reg [1023:0] out_path;
    integer errors = 0;
    integer updates = 0;
    integer samples_checked = 0;

    // LFSR (x^32+x^22+x^2+x+1), advanced per use.
    logic [31:0] lfsr;
    function automatic logic [31:0] rnd();
        logic fb;
        fb = lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0];
        lfsr = {lfsr[30:0], fb};
        return lfsr;
    endfunction

    // Monitor expectations since last reset.
    integer exp_slip_count;
    integer exp_frame_count;
    integer exp_fill_min, exp_fill_max;
    integer exp_period_min, exp_period_max;
    integer prev_interval;      // cycles between last two frame_dones
    integer frames_since_reset;
    integer cycle_count;
    integer last_frame_cycle;

    task automatic do_reset();
        begin
            rst = 1'b1;
            update = 1'b0; slip = 1'b0; rx_frame_done = 1'b0;
            repeat (4) @(posedge clk);
            #1 rst = 1'b0;
            exp_slip_count = 0;
            exp_frame_count = 0;
            exp_fill_min = 8191; exp_fill_max = 0;
            exp_period_min = 65535; exp_period_max = 0;
            frames_since_reset = 0;
            last_frame_cycle = -1;
            $fwrite(fd, "R\n");
        end
    endtask

    // Drive one frame: pulse update/slip/frame_done for 1 cycle, then idle
    // `interval-1` cycles checking the monitor sample when it appears.
    task automatic do_frame(input logic [23:0] l, input logic [23:0] r,
                            input logic s, input logic e,
                            input logic [2:0] lg, input integer interval);
        integer i;
        integer period;
        logic saw_sample;
        begin
            left_in = l; right_in = r; slip = s; en = e; log2_len = lg;
            // Held monitor inputs for this interval (random each frame).
            fifo_fill  = rnd() % 4097;
            fifo_valid = rnd() & 1;
            mute       = (rnd() % 8) == 0;
            period = (last_frame_cycle < 0) ? 0
                     : (cycle_count - last_frame_cycle);
            last_frame_cycle = cycle_count;
            update = 1'b1; rx_frame_done = 1'b1;
            @(posedge clk); #1;
            update = 1'b0; rx_frame_done = 1'b0;
            cycle_count = cycle_count + 1;
            updates = updates + 1;
            if (s) exp_slip_count = exp_slip_count + 1;
            saw_sample = 1'b0;
            for (i = 1; i < interval; i = i + 1) begin
                // sample_valid_o is registered; check the value held
                // during this cycle before the next edge.
                if (sample_valid && !saw_sample) begin
                    saw_sample = 1'b1;
                    samples_checked = samples_checked + 1;
                    if (frames_since_reset == 0) begin
                        errors = errors + 1;
                        $display("ERR sample on first frame after reset");
                    end
                    if (sample_o[15:0] !== {fifo_fill, mute, fifo_valid, s}) begin
                        errors = errors + 1;
                        $display("ERR sample packing %h fill=%0d mute=%b valid=%b slip=%b",
                                 sample_o, fifo_fill, mute, fifo_valid, s);
                    end
                    if (sample_o[31:16] !== period[15:0]) begin
                        errors = errors + 1;
                        $display("ERR sample period %0d exp %0d",
                                 sample_o[31:16], period);
                    end
                end
                @(posedge clk); #1;
                cycle_count = cycle_count + 1;
            end
            // Dump after the idle tail: the 2-stage xfade pipeline registers
            // the frame output one cycle after the update edge, so it is
            // stable (and still this frame's value) here.
            $fwrite(fd, "U %0d %0d %0d %0d %0d %0d %0d\n",
                    $signed(l), $signed(r), s, e, lg,
                    $signed(left_out), $signed(right_out));
            if (frames_since_reset > 0) begin
                if (!saw_sample) begin
                    errors = errors + 1;
                    $display("ERR missing monitor sample frame %0d", updates);
                end
                exp_frame_count = exp_frame_count + 1;
                if (fifo_fill < exp_fill_min) exp_fill_min = fifo_fill;
                if (fifo_fill > exp_fill_max) exp_fill_max = fifo_fill;
                if (period < exp_period_min) exp_period_min = period;
                if (period > exp_period_max) exp_period_max = period;
            end
            frames_since_reset = frames_since_reset + 1;
            // Cumulative monitor outputs must match at every frame end.
            if (slip_count !== exp_slip_count[31:0] ||
                frame_count !== exp_frame_count[31:0] ||
                fill_min !== exp_fill_min[12:0] ||
                fill_max !== exp_fill_max[12:0] ||
                period_min !== exp_period_min[15:0] ||
                period_max !== exp_period_max[15:0]) begin
                errors = errors + 1;
                $display("ERR monitor totals frame %0d slip %0d/%0d frame %0d/%0d fill %0d-%0d/%0d-%0d period %0d-%0d/%0d-%0d",
                         updates, slip_count, exp_slip_count,
                         frame_count, exp_frame_count,
                         fill_min, fill_max, exp_fill_min, exp_fill_max,
                         period_min, period_max,
                         exp_period_min, exp_period_max);
            end
        end
    endtask

    // Random sample value: mix of zero / full-scale / alternating
    // extremes / small / full-range, per channel independently.
    function automatic logic [23:0] rnd_sample(input logic alt_phase);
        logic [31:0] v;
        begin
            v = rnd();
            case (v[31:28])
                4'd0: rnd_sample = 24'd0;
                4'd1: rnd_sample = 24'h7FFFFF;
                4'd2: rnd_sample = 24'h800000;
                4'd3: rnd_sample = alt_phase ? 24'h7FFFFF : 24'h800000;
                4'd4: rnd_sample = {{16{v[15]}}, v[15:8]};
                default: rnd_sample = v[23:0];
            endcase
        end
    endfunction

    integer i;
    logic [31:0] v;
    logic cur_en;
    logic [2:0] cur_log2;
    integer slip_run;
    initial begin
        if (!$value$plusargs("out=%s", out_path))
            out_path = "build/tier0_xfade_dump.txt";
        if ($value$plusargs("seed=%d", seed)) begin end
        if ($value$plusargs("frames=%d", frames)) begin end
        fd = $fopen(out_path, "w");
        if (fd == 0) begin
            $display("ERR cannot open %0s", out_path);
            $finish;
        end
        lfsr = seed * 32'h9E3779B1 + 32'h1234567;
        if (lfsr == 0) lfsr = 32'hACE1ACE1;
        cycle_count = 0;
        cur_en = 1'b1; cur_log2 = 3'd2; slip_run = 0;

        do_reset();
        // Directed prefix: every log2 0..7 with a slip + fade tail,
        // en off/on, back-to-back slips, extremes, silence.
        for (i = 0; i < 8; i = i + 1) begin
            do_frame(24'sd100000 * i, -24'sd50000 * i, 1'b0, 1'b1, i[2:0], 8);
            do_frame(24'sd100000 * i + 24'sd30000, -24'sd50000 * i,
                     1'b1, 1'b1, i[2:0], 8);
            repeat (18) do_frame(rnd_sample(i[0]), rnd_sample(~i[0]),
                                 1'b0, 1'b1, i[2:0], 7);
        end
        repeat (6) do_frame(24'h7FFFFF, 24'h800000, 1'b1, 1'b1, 3'd4, 6);
        repeat (6) do_frame(24'h800000, 24'h7FFFFF, 1'b1, 1'b0, 3'd4, 6);
        repeat (20) do_frame(24'd0, 24'd0, 1'b0, 1'b1, 3'd2, 9);
        do_frame(24'h7FFFFF, 24'h7FFFFF, 1'b1, 1'b1, 3'd7, 6);
        repeat (20) do_frame(24'h800000, 24'h800000, 1'b0, 1'b1, 3'd7, 6);

        // Random bulk with mid-run resets at 1/3 and 2/3.
        while (updates < frames) begin
            if (updates == frames / 3 || updates == 2 * frames / 3)
                do_reset();
            v = rnd();
            // en/log2 change occasionally (incl. 0 and >4 clamp values).
            if (v[7:0] < 8'd6) begin
                cur_en = v[8];
                cur_log2 = v[11:9];
            end
            // Slip ~1/8, plus forced back-to-back runs.
            if (slip_run > 0) begin
                slip_run = slip_run - 1;
                do_frame(rnd_sample(v[12]), rnd_sample(v[13]), 1'b1,
                         cur_en, cur_log2, 6 + (v[16:14] % 7));
            end else if (v[20:18] == 3'd0) begin
                if (v[21]) slip_run = 1 + (v[23:22] % 3);
                do_frame(rnd_sample(v[12]), rnd_sample(v[13]), 1'b1,
                         cur_en, cur_log2, 6 + (v[16:14] % 7));
            end else begin
                do_frame(rnd_sample(v[12]), rnd_sample(v[13]), 1'b0,
                         cur_en, cur_log2, 6 + (v[16:14] % 7));
            end
        end
        $fclose(fd);
        $display("xfade_unit_tb: updates=%0d samples_checked=%0d errors=%0d seed=%0d",
                 updates, samples_checked, errors, seed);
        if (errors == 0) $display("xfade_unit_tb PASS");
        else $display("xfade_unit_tb FAIL");
        $finish;
    end
endmodule
