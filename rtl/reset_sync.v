// ==============================================================================
// Robust Internal Power-On Reset (POR) Generator
// ==============================================================================
module reset_sync (
    input  wire bck_i,
    input  wire mck_i,
    output reg  rst_internal,
    output reg  rst_mck
);

    // --------------------------------------------------------------------------
    // BCK Domain POR
    // --------------------------------------------------------------------------
    reg [1:0] por_counter = 2'd0;
    initial rst_internal = 1'b1;

    always @(posedge bck_i) begin
        if (por_counter < 2'd3) begin
            por_counter  <= por_counter + 2'd1;
            rst_internal <= 1'b1;
        end else begin
            rst_internal <= 1'b0;
        end
    end

    // --------------------------------------------------------------------------
    // MCK Domain POR
    // --------------------------------------------------------------------------
    reg [1:0] por_counter_mck = 2'd0;
    initial rst_mck = 1'b1;

    always @(posedge mck_i) begin
        if (por_counter_mck < 2'd3) begin
            por_counter_mck <= por_counter_mck + 2'd1;
            rst_mck         <= 1'b1;
        end else begin
            rst_mck         <= 1'b0;
        end
    end

endmodule
