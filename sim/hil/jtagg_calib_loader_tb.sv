`timescale 1ns/1ps
// Unit test for rtl/jtagg_calib_loader.sv: ER2 count-framed image decode,
// arbitrary 7-bit chunk payloads (incl. 0x60/0x70/0x7F), idle ignore,
// and single-cycle we/addr/data handoff.
module jtagg_calib_loader_tb;

    logic clk = 1'b0;
    logic rst_i = 1'b1;
    logic tog = 1'b0;
    logic [6:0] wdata = 7'd0;
    logic we, we_d;
    logic [3:0] addr;
    logic [23:0] data, last_data;
    logic [3:0] last_addr;

    int errors = 0;
    int we_count = 0;
    logic [3:0] we_addr;
    logic [23:0] we_data;

    jtagg_calib_loader dut (
        .clk_i(clk), .rst_i(rst_i),
        .er2_wr_toggle_i(tog), .er2_wdata_i(wdata),
        .we_o(we), .addr_o(addr), .data_o(data),
        .last_addr_o(last_addr), .last_data_o(last_data)
    );

    always #5 clk = ~clk;

    always @(posedge clk) begin
        we_d <= we;
        if (we) begin
            we_count <= we_count + 1;
            we_addr  <= addr;
            we_data  <= data;
        end
    end

    task automatic er2_write(input [6:0] v);
        begin
            wdata = v;
            #1 tog = ~tog;       // commit edge in jtck domain
            #1;
            repeat (5) @(posedge clk);  // >=4 clk_i cycles spacing
            #1;
        end
    endtask

    task automatic write_img(input [3:0] a, input [23:0] d);
        logic [27:0] word;
        begin
            word = {a, d};
            er2_write(7'h60);
            for (int k = 0; k < 4; k++)
                er2_write(word[7*k +: 7]);
        end
    endtask

    task automatic expect_img(input [3:0] a, input [23:0] d, input [8*40-1:0] what);
        begin
            if (we_count != 1 || we_addr !== a || we_data !== d ||
                last_addr !== a || last_data !== d) begin
                errors++;
                $display("FAIL %0s: we_count=%0d we_addr=%0h we_data=%06h last=%0h/%06h",
                         what, we_count, we_addr, we_data, last_addr, last_data);
            end else begin
                $display("pass %0s", what);
            end
            we_count = 0;
        end
    endtask

    initial begin
        repeat (4) @(posedge clk);
        rst_i = 1'b0;
        repeat (2) @(posedge clk);
        #1;

        // Chunk 0x75 >= 0x70 must be accepted as data, not control.
        write_img(4'h9, 24'h1D61B2);
        expect_img(4'h9, 24'h1D61B2, "chunks with 0x75");

        // Chunks equal to START (0x60) or auto-rotate (0x7F) must not reset
        // an active image. word = 0xA70307F: chunks [7F, 60, 40, 53].
        write_img(4'hA, 24'h70307F);
        expect_img(4'hA, 24'h70307F, "chunks with 0x60/0x7F");

        // Idle traffic (channel selects, ILA control, auto-rotate) is ignored.
        er2_write(7'h70);
        er2_write(7'h7F);
        er2_write(7'h04);
        repeat (4) @(posedge clk);
        #1;
        if (we_count != 0 || last_addr !== 4'hA || last_data !== 24'h70307F) begin
            errors++;
            $display("FAIL idle traffic triggered write");
        end else $display("pass idle traffic ignored");

        // Partial image: only 3 chunks, no commit.
        er2_write(7'h60);
        er2_write(7'h01);
        er2_write(7'h02);
        er2_write(7'h03);
        repeat (4) @(posedge clk);
        #1;
        if (we_count != 0) begin
            errors++;
            $display("FAIL partial image committed");
        end else $display("pass partial image no commit");
        er2_write(7'h04);   // 4th chunk -> word=0x080C101
        expect_img(4'h0, 24'h80C101, "partial completes on 4th chunk");

        // Verify we_o is a single-cycle pulse.
        if (we_d) begin
            errors++;
            $display("FAIL we_o lasted >1 cycle");
        end else $display("pass we_o single cycle");

        if (errors == 0)
            $display("[CALIB_LOADER] PASS");
        else
            $fatal(1, "[CALIB_LOADER] FAIL: %0d errors", errors);
        $finish;
    end

    initial begin
        #1000000;
        $fatal(1, "[CALIB_LOADER] timeout");
    end
endmodule
