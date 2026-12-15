`timescale 1ns/1ps
// Unit testbench for async_fifo: directed full/empty/watermark boundaries,
// dropped writes at full, ignored reads at empty, and a randomized
// asynchronous-clock run checked against a scoreboard queue.
// Small depth (16) so wrap-around and boundaries are exercised heavily.
module async_fifo_tb;

    localparam int DATA_WIDTH = 16;
    localparam int ADDR_WIDTH = 4;
    localparam int DEPTH = 1 << ADDR_WIDTH;

    logic wr_clk = 1'b0, rd_clk = 1'b0;
    logic wr_rst = 1'b1, rd_rst = 1'b1;
    logic wr_en = 1'b0, rd_en = 1'b0;
    logic [DATA_WIDTH-1:0] din = '0;
    wire  [DATA_WIDTH-1:0] dout;
    wire full, almost_full, empty, almost_empty;

    async_fifo #(.DATA_WIDTH(DATA_WIDTH), .ADDR_WIDTH(ADDR_WIDTH)) dut (
        .wr_clk(wr_clk), .wr_rst(wr_rst), .wr_en(wr_en), .din(din),
        .full(full), .almost_full(almost_full),
        .rd_clk(rd_clk), .rd_rst(rd_rst), .rd_en(rd_en), .dout(dout),
        .empty(empty), .almost_empty(almost_empty)
    );

    always #15 wr_clk = ~wr_clk;          // 30 ns
    initial begin #7; forever #23 rd_clk = ~rd_clk; end  // 46 ns, offset phase

    // ---- scoreboard ---------------------------------------------------------
    logic [DATA_WIDTH-1:0] queue [0:65535];
    int q_head = 0, q_tail = 0;
    int accepted_wr = 0, accepted_rd = 0, dropped_wr = 0, ignored_rd = 0;
    int errors = 0;
    logic last_wr_accepted = 1'b0;
    logic pending_check = 1'b0;
    logic [DATA_WIDTH-1:0] exp_dout = '0;

    always @(posedge wr_clk) begin
        last_wr_accepted <= 1'b0;
        if (!wr_rst && wr_en) begin
            if (!full) begin
                queue[q_tail] = din;
                q_tail++;
                accepted_wr++;
                last_wr_accepted <= 1'b1;
            end else begin
                dropped_wr++;
            end
        end
    end

    always @(posedge rd_clk) begin
        if (!rd_rst && rd_en) begin
            if (!empty) begin
                if (q_head >= q_tail) begin
                    errors++;
                    $display("[FAIL] read accepted but scoreboard empty at %0t", $time);
                end else begin
                    exp_dout = queue[q_head];
                    q_head++;
                    accepted_rd++;
                    pending_check = 1'b1;
                end
            end else begin
                ignored_rd++;
            end
        end
    end

    always @(negedge rd_clk) begin
        if (pending_check) begin
            pending_check = 1'b0;
            if (dout !== exp_dout) begin
                errors++;
                if (errors <= 20)
                    $display("[FAIL] dout=%h exp %h at %0t", dout, exp_dout, $time);
            end
        end
    end

    task automatic check_cond(input logic cond, input string what);
        if (!cond) begin
            errors++;
            $display("[FAIL] %s at %0t (full=%b af=%b empty=%b ae=%b q=%0d)",
                     what, $time, full, almost_full, empty, almost_empty,
                     q_tail - q_head);
        end
    endtask

    // One write attempt; returns via last_wr_accepted sampled after the edge.
    task automatic write_attempt(input [DATA_WIDTH-1:0] data);
        @(negedge wr_clk);
        din = data;
        wr_en = 1'b1;
        @(negedge wr_clk);
        wr_en = 1'b0;
    endtask

    task automatic read_attempt;
        @(negedge rd_clk);
        rd_en = 1'b1;
        @(negedge rd_clk);
        rd_en = 1'b0;
    endtask

    int seed = 32'h20261215;
    initial begin
        int seed_arg;
        if ($value$plusargs("seed=%d", seed_arg)) seed = seed_arg;
    end
    int seq, target_wr, guard;

    initial begin
        repeat (4) @(posedge wr_clk);
        @(negedge wr_clk) wr_rst = 1'b0;
        @(negedge rd_clk) rd_rst = 1'b0;
        repeat (4) @(posedge rd_clk);
        check_cond(empty && almost_empty && !full && !almost_full, "reset flags");

        // ---- fill to full, watermark checks --------------------------------
        seq = 0;
        while (!full && seq < DEPTH + 4) begin
            write_attempt(seq[DATA_WIDTH-1:0]);
            if (last_wr_accepted) seq++;
            if (seq == 7) begin
                repeat (3) @(negedge wr_clk);
                check_cond(!almost_full, "almost_full low at fill=7");
            end
            if (seq == 9) begin
                repeat (3) @(negedge wr_clk);
                check_cond(almost_full, "almost_full high at fill=9");
            end
        end
        check_cond(full, "full after filling");
        check_cond(seq == DEPTH, "exactly DEPTH writes accepted");
        check_cond(q_tail - q_head == DEPTH, "scoreboard holds DEPTH");

        // Writes at full are dropped, data must survive intact.
        for (int i = 0; i < 5; i++) write_attempt(16'hDEAD);
        check_cond(dropped_wr == 5, "5 writes dropped at full");
        check_cond(q_tail - q_head == DEPTH, "dropped writes did not enter FIFO");

        // ---- drain to empty -------------------------------------------------
        guard = 0;
        while (!empty && guard < DEPTH + 8) begin
            read_attempt;
            guard++;
            if (q_tail - q_head == 4) begin
                repeat (3) @(negedge rd_clk);
                check_cond(!almost_empty, "almost_empty low at fill=4");
            end
            if (q_tail - q_head == 2) begin
                repeat (3) @(negedge rd_clk);
                check_cond(almost_empty, "almost_empty high at fill=2");
            end
        end
        repeat (4) @(posedge rd_clk);
        check_cond(empty && almost_empty, "empty after draining");
        check_cond(q_head == q_tail, "all data read back in order");

        // Reads at empty are ignored and dout holds.
        begin
            logic [DATA_WIDTH-1:0] held;
            held = dout;
            for (int i = 0; i < 5; i++) read_attempt;
            check_cond(ignored_rd >= 5, "reads at empty ignored");
            check_cond(dout === held, "dout holds after ignored reads");
        end

        // ---- randomized async run ------------------------------------------
        target_wr = accepted_wr + 3000;
        fork
            begin : writer
                int wseq;
                wseq = 16'h1000;
                while (accepted_wr < target_wr) begin
                    @(negedge wr_clk);
                    if (($random(seed) % 100 + 100) % 100 < 70) begin
                        din = wseq[DATA_WIDTH-1:0];
                        wr_en = 1'b1;
                        @(negedge wr_clk);
                        wr_en = 1'b0;
                        if (last_wr_accepted) wseq++;
                    end else begin
                        wr_en = 1'b0;
                    end
                end
            end
            begin : reader
                while (accepted_rd < target_wr) begin
                    @(negedge rd_clk);
                    rd_en = ((($random(seed) % 100) + 100) % 100 < 65);
                end
                @(negedge rd_clk) rd_en = 1'b0;
            end
        join
        repeat (6) @(posedge rd_clk);
        check_cond(empty, "empty at end of random run");
        check_cond(q_head == q_tail, "scoreboard drained at end of random run");
        check_cond(accepted_wr == accepted_rd, "write/read counts match");

        if (errors != 0)
            $fatal(1, "[FIFO] FAIL: %0d errors (wr=%0d rd=%0d dropped=%0d ignored=%0d)",
                   errors, accepted_wr, accepted_rd, dropped_wr, ignored_rd);
        $display("[FIFO] PASS: wr=%0d rd=%0d dropped_at_full=%0d ignored_at_empty=%0d, depth=%0d",
                 accepted_wr, accepted_rd, dropped_wr, ignored_rd, DEPTH);
        $finish;
    end

    initial begin
        #20000000;
        $fatal(1, "[FIFO] timeout (wr=%0d rd=%0d q=%0d)",
               accepted_wr, accepted_rd, q_tail - q_head);
    end
endmodule
