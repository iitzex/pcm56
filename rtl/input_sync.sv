// ==============================================================================
// Double-Flop Input Synchronizers (Metastability Eradication)
// ==============================================================================
module input_sync (
    input  wire clk_i,
    input  wire rst_i,
    input  wire lrck_i,
    input  wire data_i,
    
    (* async_reg = "true" *) output reg lrck_sync_o,
    (* async_reg = "true" *) output reg data_sync_o
);

    (* async_reg = "true" *) reg lrck_sync0 = 1'b0;
    (* async_reg = "true" *) reg data_sync0 = 1'b0;

    always @(posedge clk_i or posedge rst_i) begin
        if (rst_i) begin
            lrck_sync0  <= 1'b0;
            lrck_sync_o <= 1'b0;
            data_sync0  <= 1'b0;
            data_sync_o <= 1'b0;
        end else begin
            lrck_sync0  <= lrck_i;
            lrck_sync_o <= lrck_sync0;
            data_sync0  <= data_i;
            data_sync_o <= data_sync0;
        end
    end

endmodule
