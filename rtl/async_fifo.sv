`timescale 1ns/1ps
// ==============================================================================
// Asynchronous FIFO (Elastic Buffer for Jitter Reduction)
// SystemVerilog (IEEE 1800-2012) — Yosys-compatible subset.
// Optimized for ECP5 DP16KD BRAM Block inference with output pipelining
// and programmable watermark flags for metastability margin.
// ==============================================================================
module async_fifo #(
    parameter int DATA_WIDTH         = 48,
    parameter int ADDR_WIDTH         = 10, // 1024 depth
    parameter int ALMOST_EMPTY_THRESH = 3, // Assert aempty when fill <= this
    parameter int ALMOST_FULL_THRESH  = 8  // Assert afull when space <= this
) (
    // Write Domain (Dirty I2S Clock)
    input  logic                  wr_clk,
    input  logic                  wr_rst,
    input  logic                  wr_en,
    input  logic [DATA_WIDTH-1:0] din,
    output logic                  full,
    output logic                  almost_full,

    // Read Domain (Clean Master Clock)
    input  logic                  rd_clk,
    input  logic                  rd_rst,
    input  logic                  rd_en,
    output logic [DATA_WIDTH-1:0] dout,
    output logic                  empty,
    output logic                  almost_empty,
    output logic [ADDR_WIDTH:0]   rd_fill_o
);

    localparam int DEPTH = 1 << ADDR_WIDTH;

    // Memory Array (Forced to DP16KD BRAM in ECP5)
    (* ram_style = "block" *) logic [DATA_WIDTH-1:0] mem [0:DEPTH-1];

    // Pointers
    logic [ADDR_WIDTH:0] wr_ptr = '0;
    logic [ADDR_WIDTH:0] rd_ptr = '0;
    
    // Gray Code Pointers
    logic [ADDR_WIDTH:0] wr_ptr_gray = '0;
    logic [ADDR_WIDTH:0] rd_ptr_gray = '0;

    // Synchronizers (Multi-flop synchronizers for Clock Domain Crossing)
    (* async_reg = "true" *) logic [ADDR_WIDTH:0] wr_ptr_gray_sync1 = '0;
    (* async_reg = "true" *) logic [ADDR_WIDTH:0] wr_ptr_gray_sync2 = '0;
    (* async_reg = "true" *) logic [ADDR_WIDTH:0] rd_ptr_gray_sync1 = '0;
    (* async_reg = "true" *) logic [ADDR_WIDTH:0] rd_ptr_gray_sync2 = '0;

    // Data output register
    logic [DATA_WIDTH-1:0] dout_reg = '0;
    assign dout = dout_reg;

    // Binary to Gray conversion helpers
    wire [ADDR_WIDTH:0] wr_ptr_next = wr_ptr + 1'b1;
    wire [ADDR_WIDTH:0] rd_ptr_next = rd_ptr + 1'b1;
    wire [ADDR_WIDTH:0] wr_ptr_gray_next = wr_ptr_next ^ (wr_ptr_next >> 1);
    wire [ADDR_WIDTH:0] rd_ptr_gray_next = rd_ptr_next ^ (rd_ptr_next >> 1);

    // Empty and Full Flag Logic (Gray code comparisons)
    assign empty = (rd_ptr_gray == wr_ptr_gray_sync2);
    assign full  = (wr_ptr_gray == {~rd_ptr_gray_sync2[ADDR_WIDTH:ADDR_WIDTH-1], rd_ptr_gray_sync2[ADDR_WIDTH-2:0]});

    // --------------------------------------------------------------------------
    // Gray-to-Binary conversion (unrolled via generate)
    // --------------------------------------------------------------------------
    wire [ADDR_WIDTH:0] rd_wr_ptr_bin;
    wire [ADDR_WIDTH:0] rd_rd_ptr_bin;
    wire [ADDR_WIDTH:0] wr_rd_ptr_bin;
    wire [ADDR_WIDTH:0] wr_wr_ptr_bin;

    genvar gi;
    generate
        for (gi = 0; gi <= ADDR_WIDTH; gi++) begin : g_gray2bin
            if (gi == ADDR_WIDTH) begin
                assign rd_wr_ptr_bin[gi] = wr_ptr_gray_sync2[gi];
                assign rd_rd_ptr_bin[gi] = rd_ptr_gray[gi];
                assign wr_rd_ptr_bin[gi] = rd_ptr_gray_sync2[gi];
                assign wr_wr_ptr_bin[gi] = wr_ptr_gray[gi];
            end else begin
                assign rd_wr_ptr_bin[gi] = rd_wr_ptr_bin[gi+1] ^ wr_ptr_gray_sync2[gi];
                assign rd_rd_ptr_bin[gi] = rd_rd_ptr_bin[gi+1] ^ rd_ptr_gray[gi];
                assign wr_rd_ptr_bin[gi] = wr_rd_ptr_bin[gi+1] ^ rd_ptr_gray_sync2[gi];
                assign wr_wr_ptr_bin[gi] = wr_wr_ptr_bin[gi+1] ^ wr_ptr_gray[gi];
            end
        end
    endgenerate

    // Read-Domain Watermark: almost_empty when fill <= threshold
    wire [ADDR_WIDTH:0] rd_fill = rd_wr_ptr_bin - rd_rd_ptr_bin;
    assign rd_fill_o = rd_fill;
    always_ff @(posedge rd_clk or posedge rd_rst) begin
        if (rd_rst)
            almost_empty <= 1'b1;
        else
            almost_empty <= (rd_fill <= ALMOST_EMPTY_THRESH);
    end

    // Write-Domain Watermark: almost_full when space <= threshold
    wire [ADDR_WIDTH:0] wr_fill = wr_wr_ptr_bin - wr_rd_ptr_bin;
    always_ff @(posedge wr_clk or posedge wr_rst) begin
        if (wr_rst)
            almost_full <= 1'b0;
        else
            almost_full <= (wr_fill >= DEPTH - ALMOST_FULL_THRESH);
    end

    // --------------------------------------------------------------------------
    // Write Pointer Logic (Write Domain)
    // --------------------------------------------------------------------------
    always_ff @(posedge wr_clk or posedge wr_rst) begin
        if (wr_rst) begin
            wr_ptr      <= '0;
            wr_ptr_gray <= '0;
        end else if (wr_en && !full) begin
            wr_ptr      <= wr_ptr_next;
            wr_ptr_gray <= wr_ptr_gray_next;
        end
    end

    // BRAM Write Port (Must be purely synchronous for ECP5 inference)
    always_ff @(posedge wr_clk) begin
        if (wr_en && !full) begin
            mem[wr_ptr[ADDR_WIDTH-1:0]] <= din;
        end
    end

    // --------------------------------------------------------------------------
    // Read Pointer Logic (Read Domain)
    // --------------------------------------------------------------------------
    always_ff @(posedge rd_clk or posedge rd_rst) begin
        if (rd_rst) begin
            rd_ptr      <= '0;
            rd_ptr_gray <= '0;
        end else if (rd_en && !empty) begin
            rd_ptr      <= rd_ptr_next;
            rd_ptr_gray <= rd_ptr_gray_next;
        end
    end
    
    // BRAM Read Port (Must not have asynchronous reset for ECP5 DP16KD inference)
    always_ff @(posedge rd_clk) begin
        if (rd_en && !empty) begin
            dout_reg <= mem[rd_ptr[ADDR_WIDTH-1:0]];
        end
    end

    // --------------------------------------------------------------------------
    // CDC Gray Pointer Synchronizers
    // --------------------------------------------------------------------------
    // Synchronize wr_ptr_gray to rd_clk domain
    always_ff @(posedge rd_clk or posedge rd_rst) begin
        if (rd_rst) begin
            wr_ptr_gray_sync1 <= '0;
            wr_ptr_gray_sync2 <= '0;
        end else begin
            wr_ptr_gray_sync1 <= wr_ptr_gray;
            wr_ptr_gray_sync2 <= wr_ptr_gray_sync1;
        end
    end

    // Synchronize rd_ptr_gray to wr_clk domain
    always_ff @(posedge wr_clk or posedge wr_rst) begin
        if (wr_rst) begin
            rd_ptr_gray_sync1 <= '0;
            rd_ptr_gray_sync2 <= '0;
        end else begin
            rd_ptr_gray_sync1 <= rd_ptr_gray;
            rd_ptr_gray_sync2 <= rd_ptr_gray_sync1;
        end
    end

endmodule
