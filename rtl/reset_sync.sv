`timescale 1ns/1ps
// ==============================================================================
// Reset Generator with Power-On-Reset (POR) Hold and External Active-Low Input.
// Reset asserts asynchronously and deasserts synchronously per clock domain.
// SystemVerilog (IEEE 1800-2012) — Yosys-compatible subset.
// ==============================================================================
module reset_sync (
    input  logic bck_i,
    input  logic mck_i,
    input  logic rst_ni,
    output logic rst_internal,
    output logic rst_mck
);

    // Number of cycles to hold POR active (3 clock cycles)
    localparam logic [1:0] POR_DONE = 2'd3;

    // --------------------------------------------------------------------------
    // BCK Domain Power-On Reset (POR)
    // --------------------------------------------------------------------------
    logic [1:0] por_counter = 2'd0;
    initial rst_internal = 1'b1;

    always_ff @(posedge bck_i or negedge rst_ni) begin
        if (!rst_ni) begin
            por_counter  <= 2'd0;
            rst_internal <= 1'b1;
        end else if (por_counter < POR_DONE) begin
            por_counter  <= por_counter + 2'd1;
            rst_internal <= 1'b1;
        end else begin
            rst_internal <= 1'b0;
        end
    end

    // --------------------------------------------------------------------------
    // MCK Domain Power-On Reset (POR)
    // --------------------------------------------------------------------------
    logic [1:0] por_counter_mck = 2'd0;
    initial rst_mck = 1'b1;

    always_ff @(posedge mck_i or negedge rst_ni) begin
        if (!rst_ni) begin
            por_counter_mck <= 2'd0;
            rst_mck         <= 1'b1;
        end else if (por_counter_mck < POR_DONE) begin
            por_counter_mck <= por_counter_mck + 2'd1;
            rst_mck         <= 1'b1;
        end else begin
            rst_mck         <= 1'b0;
        end
    end

endmodule
