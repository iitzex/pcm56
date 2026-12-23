`timescale 1ns/1ps
// ==============================================================================
// JTAGG ER2 Calibration Register Loader (HIL builds only)
//
// Host -> FPGA writes use the 7-bit ER2 payload exported by ecp5_jtagg_ila
// (er2_wr_toggle_o / er2_wdata_o); ER1 shift-in is read-only in ecp5-JTAGG.
// A calibration image is exactly 5 committed ER2 writes (count-framed):
//   0x60          START (idle state only; resets chunk state)
//   next 4 writes chunk k = word[7*k +: 7], k = 0..3, any 7-bit value
// where word = {addr[3:0], data[23:0]} (28 bits, LSB-first chunks).
// The 4th chunk emits a one-cycle we_o with addr_o/data_o, and updates
// last_addr_o/last_data_o. After an image completes, ER2 traffic (channel
// selects, ILA control 0x70..0x77, auto-rotate 0x7F) is ignored until the
// next START; host must not interleave other ER2 writes inside an image.
//
// CDC: er2_wr_toggle is double-synchronized into clk_i; er2_wdata is latched
// at the commit edge in ecp5_jtagg_debug and held stable until the next
// commit. Host must space consecutive ER2 commits by >= 4 clk_i cycles.
// ==============================================================================
module jtagg_calib_loader #(
    parameter int ADDR_WIDTH = 4,
    parameter int DATA_WIDTH = 24
) (
    input  logic                  clk_i,
    input  logic                  rst_i,
    input  logic                  er2_wr_toggle_i,
    input  logic [6:0]            er2_wdata_i,
    output logic                  we_o,
    output logic [ADDR_WIDTH-1:0] addr_o,
    output logic [DATA_WIDTH-1:0] data_o,
    output logic [ADDR_WIDTH-1:0] last_addr_o,
    output logic [DATA_WIDTH-1:0] last_data_o
);

    localparam logic [6:0] ER2_START = 7'h60;
    localparam int IMG_WIDTH = ADDR_WIDTH + DATA_WIDTH;

    /* verilator lint_off PROCASSINIT */
    logic [2:0] tog_sync = 3'd0;
    logic [2:0] chunk_idx = 3'd4;  // 0..3 active, >=4 idle/done
    logic [IMG_WIDTH-1:0] img_shift = '0;
    logic we_r = 1'b0;
    logic [ADDR_WIDTH-1:0] addr_r = '0;
    logic [DATA_WIDTH-1:0] data_r = '0;
    /* verilator lint_on PROCASSINIT */

    wire tog_pulse = tog_sync[2] ^ tog_sync[1];
    wire [IMG_WIDTH-1:0] img_next = {er2_wdata_i, img_shift[IMG_WIDTH-1:7]};

    assign we_o = we_r;
    assign addr_o = addr_r;
    assign data_o = data_r;
    assign last_addr_o = addr_r;
    assign last_data_o = data_r;

    always_ff @(posedge clk_i or posedge rst_i) begin
        if (rst_i) begin
            tog_sync  <= 3'd0;
            chunk_idx <= 3'd4;
            img_shift <= '0;
            we_r      <= 1'b0;
            addr_r    <= '0;
            data_r    <= '0;
        end else begin
            tog_sync <= {tog_sync[1:0], er2_wr_toggle_i};
            we_r     <= 1'b0;
            if (tog_pulse) begin
                if (chunk_idx >= 3'd4 && er2_wdata_i == ER2_START) begin
                    chunk_idx <= 3'd0;
                    img_shift <= '0;
                end else if (chunk_idx <= 3'd3) begin
                    img_shift <= img_next;
                    if (chunk_idx == 3'd3) begin
                        we_r   <= 1'b1;
                        addr_r <= img_next[IMG_WIDTH-1:DATA_WIDTH];
                        data_r <= img_next[DATA_WIDTH-1:0];
                    end
                    chunk_idx <= chunk_idx + 3'd1;
                end
                // Otherwise idle: ignore channel selects / control writes.
            end
        end
    end

endmodule
