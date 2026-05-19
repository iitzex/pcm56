// ==============================================================================
// Asynchronous FIFO (Elastic Buffer for Jitter Reduction)
// ==============================================================================
module async_fifo #(
    parameter DATA_WIDTH = 48,
    parameter ADDR_WIDTH = 10 // 1024 depth
) (
    // Write Domain (Dirty I2S Clock)
    input  wire                  wr_clk,
    input  wire                  wr_rst,
    input  wire                  wr_en,
    input  wire [DATA_WIDTH-1:0] din,
    output wire                  full,

    // Read Domain (Clean Master Clock)
    input  wire                  rd_clk,
    input  wire                  rd_rst,
    input  wire                  rd_en,
    output wire [DATA_WIDTH-1:0] dout,
    output wire                  empty
);

    localparam DEPTH = 1 << ADDR_WIDTH;

    // Memory Array (Inferred as DP16KD BRAM in ECP5)
    reg [DATA_WIDTH-1:0] mem [0:DEPTH-1];

    // Pointers
    reg [ADDR_WIDTH:0] wr_ptr = 0;
    reg [ADDR_WIDTH:0] rd_ptr = 0;
    
    // Gray Code Pointers
    reg [ADDR_WIDTH:0] wr_ptr_gray = 0;
    reg [ADDR_WIDTH:0] rd_ptr_gray = 0;

    // Synchronizers
    (* async_reg = "true" *) reg [ADDR_WIDTH:0] wr_ptr_gray_sync1 = 0;
    (* async_reg = "true" *) reg [ADDR_WIDTH:0] wr_ptr_gray_sync2 = 0;
    (* async_reg = "true" *) reg [ADDR_WIDTH:0] rd_ptr_gray_sync1 = 0;
    (* async_reg = "true" *) reg [ADDR_WIDTH:0] rd_ptr_gray_sync2 = 0;

    // Data output register
    reg [DATA_WIDTH-1:0] dout_reg = 0;
    assign dout = dout_reg;

    // Binary to Gray
    wire [ADDR_WIDTH:0] wr_ptr_next = wr_ptr + {{ADDR_WIDTH{1'b0}}, 1'b1};
    wire [ADDR_WIDTH:0] rd_ptr_next = rd_ptr + {{ADDR_WIDTH{1'b0}}, 1'b1};
    wire [ADDR_WIDTH:0] wr_ptr_gray_next = wr_ptr_next ^ (wr_ptr_next >> 1);
    wire [ADDR_WIDTH:0] rd_ptr_gray_next = rd_ptr_next ^ (rd_ptr_next >> 1);

    // Empty and Full Logic
    assign empty = (rd_ptr_gray == wr_ptr_gray_sync2);
    assign full  = (wr_ptr_gray == {~rd_ptr_gray_sync2[ADDR_WIDTH:ADDR_WIDTH-1], rd_ptr_gray_sync2[ADDR_WIDTH-2:0]});

    // Write Pointer Logic
    always @(posedge wr_clk or posedge wr_rst) begin
        if (wr_rst) begin
            wr_ptr      <= 0;
            wr_ptr_gray <= 0;
        end else if (wr_en && !full) begin
            wr_ptr      <= wr_ptr_next;
            wr_ptr_gray <= wr_ptr_gray_next;
        end
    end

    // BRAM Write Port (Must be purely synchronous for ECP5 inference)
    always @(posedge wr_clk) begin
        if (wr_en && !full) begin
            mem[wr_ptr[ADDR_WIDTH-1:0]] <= din;
        end
    end

    // Read Domain Logic
    always @(posedge rd_clk or posedge rd_rst) begin
        if (rd_rst) begin
            rd_ptr      <= 0;
            rd_ptr_gray <= 0;
        end else if (rd_en && !empty) begin
            rd_ptr      <= rd_ptr_next;
            rd_ptr_gray <= rd_ptr_gray_next;
        end
    end
    
    // BRAM Read Port (Must not have asynchronous reset for ECP5 DP16KD inference)
    always @(posedge rd_clk) begin
        if (rd_en && !empty) begin
            dout_reg    <= mem[rd_ptr[ADDR_WIDTH-1:0]];
        end
    end

    // Synchronizers (wr_ptr_gray to rd_clk)
    always @(posedge rd_clk or posedge rd_rst) begin
        if (rd_rst) begin
            wr_ptr_gray_sync1 <= 0;
            wr_ptr_gray_sync2 <= 0;
        end else begin
            wr_ptr_gray_sync1 <= wr_ptr_gray;
            wr_ptr_gray_sync2 <= wr_ptr_gray_sync1;
        end
    end

    // Synchronizers (rd_ptr_gray to wr_clk)
    always @(posedge wr_clk or posedge wr_rst) begin
        if (wr_rst) begin
            rd_ptr_gray_sync1 <= 0;
            rd_ptr_gray_sync2 <= 0;
        end else begin
            rd_ptr_gray_sync1 <= rd_ptr_gray;
            rd_ptr_gray_sync2 <= rd_ptr_gray_sync1;
        end
    end

endmodule
