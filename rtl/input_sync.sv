`timescale 1ns/1ps
// ==============================================================================
// Double-Flop Input Synchronizers (Metastability Eradication)
// SystemVerilog (IEEE 1800-2012) — Yosys-compatible subset.
// ==============================================================================
module input_sync (
    input  logic clk_i,
    input  logic rst_i,
    input  logic lrck_i,
    input  logic data_i,
    
    (* async_reg = "true" *) output logic lrck_sync_o,
    (* async_reg = "true" *) output logic data_sync_o
);

    (* async_reg = "true" *) logic lrck_meta = 1'b0;
    (* async_reg = "true" *) logic data_meta = 1'b0;

    always_ff @(posedge clk_i or posedge rst_i) begin
        if (rst_i) begin
            lrck_meta   <= 1'b0;
            lrck_sync_o <= 1'b0;
            data_meta   <= 1'b0;
            data_sync_o <= 1'b0;
        end else begin
            lrck_meta   <= lrck_i;
            lrck_sync_o <= lrck_meta;
            data_meta   <= data_i;
            data_sync_o <= data_meta;
        end
    end

endmodule
