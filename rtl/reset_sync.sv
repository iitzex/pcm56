// ==============================================================================
// Reset generator with power-on hold and external active-low reset input.
// Reset asserts asynchronously and deasserts synchronously per clock domain.
// ==============================================================================
module reset_sync (
    input  wire bck_i,
    input  wire mck_i,
    input  wire rst_ni,
    output reg  rst_internal,
    output reg  rst_mck
);

    localparam [1:0] POR_DONE = 2'd3;

    // --------------------------------------------------------------------------
    // BCK Domain POR
    // --------------------------------------------------------------------------
    reg [1:0] por_counter = 2'd0;
    initial rst_internal = 1'b1;

    always @(posedge bck_i or negedge rst_ni) begin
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
    // MCK Domain POR
    // --------------------------------------------------------------------------
    reg [1:0] por_counter_mck = 2'd0;
    initial rst_mck = 1'b1;

    always @(posedge mck_i or negedge rst_ni) begin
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
